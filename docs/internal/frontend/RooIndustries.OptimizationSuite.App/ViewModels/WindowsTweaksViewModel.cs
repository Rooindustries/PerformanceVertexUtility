using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using System.Security.AccessControl;
using System.Security.Principal;
using CommunityToolkit.Mvvm.ComponentModel;
using CommunityToolkit.Mvvm.Input;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.Optimizer;

namespace RooIndustries.OptimizationSuite.ViewModels;

public sealed record TweakChoice(string Id, string Name)
{
    public override string ToString() => Name;
}
public sealed record TweakAlternative(string Name, IRelayCommand OpenCommand);
public partial class WindowsTweakRow : ObservableObject
{
    public override string ToString() => Name;
    public TweakDefinition Definition { get; }
    public string Id => Definition.Id;
    [ObservableProperty]
    [NotifyPropertyChangedFor(nameof(DetailsAccessibleName))]
    [NotifyPropertyChangedFor(nameof(ActionAccessibleName))]
    [NotifyPropertyChangedFor(nameof(CurrentAccessibleName))]
    private string _name;
    public string Category => Definition.Category;
    public TweakPresentation Presentation { get; }
    public string SectionId => Presentation.Section;
    public string Topic => Presentation.Topic ?? Category;
    public bool IsNetwork => SectionId == "network";
    public string Scope
    {
        get
        {
            var options = Definition.Options.Where(option => !_resetIds.Contains(option.Id) && OfferedHere?.Contains(option.Id) != false).ToArray();
            if (options.Length == 0) options = Definition.Options;
            return options.SelectMany(option => option.Controls ?? []).Any(control => control.Address.Kind == "timer-startup") ? "This user" : options.SelectMany(option => option.Changes).FirstOrDefault()?.Address.Hive switch
            {
                "CurrentUser" => "This user", "Users" => "Sign-in screen", "LocalMachine" => "Entire PC", _ => "This PC",
            };
        }
    }
    public string Context => Topic + " · " + Scope;
    public string Description => Presentation.Summary ?? Presentation.Description ?? "";
    public string Help => WindowsTweakPresentation.Help(Definition);
    public string Sources => string.Join(" · ", Definition.Sources.Select(source => source.Product).Distinct());
    public string Refresh => WindowsTweakPresentation.Refresh(Definition.Refresh);
    public bool NeedsRestart => Definition.Refresh is "restart" or "Restart Windows." or "Restart Windows to activate adapter DNS settings.";
    public string RestartNote => NeedsRestart ? "Restart needed" : "";
    public string DetailsAccessibleName => Name + " details";
    public string ActionAccessibleName => "Change " + Name + " to";
    public string Title => WindowsTweakPresentation.Title(Presentation, Name, Action, _resetIds.Contains(Action.Id));
    public string SelectionAccessibleName => Title;
    public string Location => string.Join("\n", Definition.Options.SelectMany(option => option.Changes).Select(change => RegistryRoots.GetValueOrDefault(change.Address.Hive, change.Address.Hive) + "\\" + change.Address.KeyPath + "\\" + change.Address.ValueName).Distinct(StringComparer.OrdinalIgnoreCase));
    private static readonly Dictionary<string, string> RegistryRoots = new(StringComparer.OrdinalIgnoreCase)
    {
        ["LocalMachine"] = "HKEY_LOCAL_MACHINE", ["HKLM"] = "HKEY_LOCAL_MACHINE", ["HKEY_LOCAL_MACHINE"] = "HKEY_LOCAL_MACHINE",
        ["CurrentUser"] = "HKEY_CURRENT_USER", ["HKCU"] = "HKEY_CURRENT_USER", ["HKEY_CURRENT_USER"] = "HKEY_CURRENT_USER",
        ["Users"] = "HKEY_USERS", ["HKU"] = "HKEY_USERS", ["HKEY_USERS"] = "HKEY_USERS",
    };
    public static string RegistryPath(string search) => System.Text.RegularExpressions.Regex.Replace(search, @"^(?:Computer\\)?(HK\w+(?=:?$)|\w+(?=:?\\)):?\\?",
        match => RegistryRoots.TryGetValue(match.Groups[1].Value, out var root) ? root + "\\" : match.Value, System.Text.RegularExpressions.RegexOptions.IgnoreCase);
    protected override void OnPropertyChanged(PropertyChangedEventArgs e)
    {
        base.OnPropertyChanged(e);
        if (e.PropertyName is not (nameof(Name) or nameof(Action))) return;
        OnPropertyChanged(nameof(Title)); OnPropertyChanged(nameof(SelectionAccessibleName));
    }
    public string CurrentAccessibleName => Name + ": current value " + Current;
    public string ActionAutomationId => Id + ".value";
    public string SelectionAutomationId => Id + ".select";
    public string DetailsAutomationId => Id + ".details";
    public TweakChoice[] Choices { get; }
    public TweakChoice[] ActionChoices { get; }
    public TweakAlternative[] Alternatives { get; }
    private TweakChoice _action;
    private bool _actionPicked;
    public TweakChoice Action
    {
        get => _action;
        set
        {
            if (value is null || !ActionChoices.Contains(value) || !SetProperty(ref _action, value)) return;
            _actionPicked = true;
            if (ToggleOn) Selected = value == AppliedChoice && Saved.Id.Length == 0 ? Unpicked : value;
            OnPropertyChanged(nameof(ActionNote));
        }
    }
    private TweakChoice _selected;
    public TweakChoice Selected
    {
        get => _selected;
        set
        {
            if (value is null) return;
            var turningOff = _queuingRevert; _queuingRevert = false;
            if (!SetProperty(ref _selected, value)) { if (_pendingOff != turningOff) { _pendingOff = turningOff; SyncToggle(); NotifyPending(); } return; }
            _pendingOff = turningOff;
            if (!_pendingOff) AppliedChoice = FindApplied(_observed);
            if (value.Id.Length > 0 && !_pendingOff && ActionChoices.Contains(value) && (value == AppliedChoice || !IsSet(value.Id))) _action = value;
            else if (value.Id.Length == 0 && AppliedChoice is not null) _action = AppliedChoice;
            UpdatePicker(); SyncToggle(); NotifyPending(); OnPropertyChanged(nameof(Action)); OnPropertyChanged(nameof(ActionNote)); OnPropertyChanged(nameof(CanApplySelected)); OnPropertyChanged(nameof(ChoiceStatus));
        }
    }
    [ObservableProperty]
    [NotifyPropertyChangedFor(nameof(CurrentAccessibleName))]
    private string _current = "Not checked";
    [ObservableProperty] private string _detail = "";
    [ObservableProperty] private bool _available;
    [ObservableProperty] private bool _toggleOn;
    private bool _syncingToggle;
    private bool _pendingOff;
    private bool _queuingRevert;
    private readonly TweakChoice _recommended;
    private readonly HashSet<string> _resetIds;
    private readonly HashSet<string> _alreadyDefault;
    private TweakSettingStatus? _observed;
    public TweakChoice? AppliedChoice { get; private set; }
    public bool IsApplied => AppliedChoice is not null;
    private static readonly string[] LackedHere = ["Win32 1060", "0x80070002", "Windows driver", "Office installation", "devices expose", "No active adapter", "is not installed", "is not available with", "Hard-linked file permissions", "doesn't let administrators change the"];
    private static bool PcLacks(string error) => !error.Contains("couldn't load its PowerShell commands", StringComparison.Ordinal)
        && (error.StartsWith("No choice applies", StringComparison.Ordinal) || AppLog.Refusal(error) is not null || LackedHere.Any(text => error.Contains(text, StringComparison.Ordinal)));
    private static bool NoRawPolicy(System.Text.Json.JsonElement value) => value.TryGetProperty(MitigationControl.SnapshotField, out var raw) && raw.ValueKind == System.Text.Json.JsonValueKind.Object
        && raw.TryGetProperty("MitigationOptions", out var options) && options.ValueKind == System.Text.Json.JsonValueKind.Null && raw.TryGetProperty("MitigationAuditOptions", out var audit) && audit.ValueKind == System.Text.Json.JsonValueKind.Null;
    private static string[] MitigationFields(TweakDefinition definition) => definition.Options.SelectMany(option => option.Controls ?? []).Where(control => control.Address.Kind == "mitigations" && control.Value.ValueKind == System.Text.Json.JsonValueKind.Object)
        .SelectMany(control => control.Value.EnumerateObject()).Where(property => property.Value.ValueKind is System.Text.Json.JsonValueKind.String or System.Text.Json.JsonValueKind.False or System.Text.Json.JsonValueKind.True).Select(property => property.Name).Distinct(StringComparer.Ordinal).ToArray();
    private static string? RegistryText(RegistryValueData value) => value.Type switch
    {
        4 when value.Bytes.Length == 4 => BitConverter.ToUInt32(value.Bytes).ToString(System.Globalization.CultureInfo.InvariantCulture),
        11 when value.Bytes.Length == 8 => BitConverter.ToUInt64(value.Bytes).ToString(System.Globalization.CultureInfo.InvariantCulture),
        1 or 2 when value.Bytes.Length % 2 == 0 && System.Text.Encoding.Unicode.GetString(value.Bytes).TrimEnd('\0') is { Length: > 0 and <= 40 } text && !text.Contains('\0') => text,
        _ => null,
    };
    private static bool WindowsDefault(TweakSettingStatus status, Dictionary<string, System.Text.Json.JsonElement> defaults) =>
        status.Observations.All(read => read.Value is not { } data || defaults.TryGetValue(read.Address.ValueName!, out var value) && (value.ValueKind == System.Text.Json.JsonValueKind.Number
            ? data is { Type: 4, Bytes.Length: 4 } && value.TryGetUInt32(out var number) && BitConverter.ToUInt32(data.Bytes) == number
            : value.ValueKind == System.Text.Json.JsonValueKind.String && data is { Type: 1 or 2 } && data.Bytes.Length % 2 == 0 && System.Text.Encoding.Unicode.GetString(data.Bytes).TrimEnd('\0') == value.GetString()))
        && (status.Controls ?? []).All(control => defaults.TryGetValue(control.Address.Property, out var value) && ControlValues.Equal(control.Value, value));
    private bool PerDevice => Definition.Options.Any(option => option.Changes.Any(change => change.Selector is not null) || (option.Controls ?? []).Any(control => control.Address.Kind is "device-power" or "network-adapter"));
    private static bool DevicesDiffer(TweakSettingStatus status) => status.Observations is [var first, _, ..] observed && observed.Any(read => !TweakRead.SameValue(read.Value, first.Value))
        || status.Controls is [{ Value.ValueKind: System.Text.Json.JsonValueKind.Object } control] && control.Value.EnumerateObject().Select(device => device.Value.GetRawText()).Distinct(StringComparer.Ordinal).Count() > 1;
    private static string? AdapterFields(TweakControlRead control)
    {
        var devices = control.Value.EnumerateObject().Select(device => device.Value).ToArray();
        if (devices.Length == 0 || devices.Any(device => device.ValueKind != System.Text.Json.JsonValueKind.Object || device.GetRawText() != devices[0].GetRawText())
            || devices[0].EnumerateObject().Any(field => field.Value.ValueKind is not (System.Text.Json.JsonValueKind.True or System.Text.Json.JsonValueKind.False))) return null;
        var on = devices[0].EnumerateObject().Where(field => field.Value.ValueKind == System.Text.Json.JsonValueKind.True).Select(field => field.Name switch { "ipv4v1" => "IPv4 version 1", "ipv4" => "IPv4", "ipv6" => "IPv6", _ => field.Name }).ToArray();
        return on.Length == 0 ? null : "On for " + (on.Length == 1 ? on[0] : string.Join(", ", on[..^1]) + " and " + on[^1]);
    }
    public static string? SampleSubmission(int value) => value switch { 0 => "Always ask before sending", 1 => "Windows default", 2 => "Never send samples", 3 => "Send all samples automatically", _ => null };
    private static string? ServiceState(TweakControlRead control) => (control.Address.Property, control.Value.ValueKind) switch
    {
        ("startup", System.Text.Json.JsonValueKind.Number) => control.Value.GetInt32() switch { 0 => "Boot", 1 => "System", 2 => "Automatic", 3 => "Manual", 4 => "Disabled", _ => null },
        ("running", System.Text.Json.JsonValueKind.True or System.Text.Json.JsonValueKind.False) => control.Value.GetBoolean() ? "Running" : "Stopped",
        ("delayed-start", System.Text.Json.JsonValueKind.True or System.Text.Json.JsonValueKind.False) => control.Value.GetBoolean() ? "Delayed start" : "No delayed start",
        _ => null,
    };
    public bool CouldNotCheck => _observed is { Error: { } error } && error != TweakEngine.FeaturesPending && !PcLacks(error);
    public bool CanRetry => CouldNotCheck;
    private bool NeedsRepair => _observed is { Error: null } status && status.Controls?.Any(control => control.NeedsRepair is not null) == true;
    public RelayCommand RetryCommand { get; }
    public string RetryAutomationId => Id + ".retry";
    public bool UnavailableHere => !CouldNotCheck && _observed is { } status && (status.Supported == false || status.Error is { } error && PcLacks(error) || _onlyDefaultHere);
    public bool HasPendingChange => Selected.Id.Length > 0 && Selected != AppliedChoice && !IsSet(Selected.Id);
    public TweakChoice? RevertChoice => ActionChoices.FirstOrDefault(choice => _resetIds.Contains(choice.Id) && choice != AppliedChoice && !HiddenHere(choice.Id))
        ?? (ActionChoices.Length == 2 && AppliedChoice is not null ? ActionChoices.First(choice => choice != AppliedChoice) : null);
    public string StateLabel => _pendingOff ? "Will turn off" : HasPendingChange ? "Will turn on" : IsApplied ? "On" : "Off";
    public bool HasToggle => ActionChoices.Length > 0;
    public TweakChoice[] PickerChoices => _pickerChoices;
    private TweakChoice[] _pickerChoices;
    public bool HasValuePicker => PickerChoices.Length > 1;
    private TweakContext? _context;
    private string[]? OfferedHere => _observed?.AvailableChoices ?? (_context is { } context ? Definition.Options.Where(option => TweakEngine.SupportsWindows(Definition, option, context)).Select(option => option.Id).ToArray() : null);
    private bool HiddenHere(string id) => OfferedHere is { } available && Definition.Options.FirstOrDefault(option => option.Id == id) is { } option
        && (Definition.Options.Any(other => other.Replaces == id && available.Contains(other.Id) && other.Availability is { Length: > 0 } gates && gates.All(gate => !gate.Editions.Contains("*")))
            || !available.Contains(id) && option.Replaces is { } replaced && available.Contains(replaced));
    private void UpdatePicker()
    {
        var shown = ActionChoices.Where(choice => choice == _action || choice == _selected || !HiddenHere(choice.Id)).ToArray();
        if (shown.SequenceEqual(_pickerChoices)) return;
        _pickerChoices = shown;
        OnPropertyChanged(nameof(PickerChoices)); OnPropertyChanged(nameof(HasValuePicker)); OnPropertyChanged(nameof(ShowValuePicker)); OnPropertyChanged(nameof(ShowValueText)); OnPropertyChanged(nameof(Action));
    }
    [ObservableProperty]
    [NotifyPropertyChangedFor(nameof(ShowValuePicker))]
    [NotifyPropertyChangedFor(nameof(ShowValueText))]
    [NotifyPropertyChangedFor(nameof(SimpleState))]
    [NotifyPropertyChangedFor(nameof(StateText))]
    private bool _showDetails = true;
    partial void OnShowDetailsChanged(bool value) { if (!value && Selected.Id.Length == 0) SettleAction(); }
    public bool ShowValuePicker => ShowDetails && HasValuePicker;
    public bool ShowValueText => ShowDetails && !HasValuePicker;
    public string SimpleState => ShowDetails ? "" : CouldNotCheck ? "Couldn't check" : _pendingOff ? "Will go back to " + (_resetIds.Contains(Selected.Id) ? "Windows default" : WindowsTweakPresentation.PlainChoice(Selected.Name)) : NeedsRepair ? "Needs repair" : UnavailableHere ? "Not available here" : "";
    public string StateText => SimpleState.Length == 0 ? RestartNote : _pendingOff && RestartNote.Length > 0 ? SimpleState + "\n" + RestartNote : SimpleState;
    public string ToggleOnLabel => "On";
    public string ToggleOffLabel => "Off";
    public string ActionNote => Action.Name == "Use Windows default" ? "Returns this setting to Windows' default. A Windows policy may still override it." : "";
    public bool CanApplySelected => CanApplyChoice(Selected.Id);
    public bool CanApplyChoice(string id) => id.Length > 0 && Available && _observed?.AvailableChoices?.Contains(id) != false;
    public string ChoiceStatus => _cannotRevert ? "Already on. This one can't be turned off from here." : Selected.Id.Length == 0 || CanApplySelected ? "" : "Picked · save for later";
    public string Problem => _observed is null || _observed.Error == TweakEngine.FeaturesPending || Available && !NeedsRepair ? "" : Detail;
    public bool IsSet(string id) => _observed is { Supported: true, Error: null } status && status.ConfiguredChoices.Contains(id);
    public bool WouldChange(string id) => _observed is null || CanApplyChoice(id) && !IsSet(id);
    private bool _cannotRevert;
    private bool _onlyDefaultHere;
    partial void OnToggleOnChanged(bool value)
    {
        if (_syncingToggle || !HasToggle) return;
        _cannotRevert = false;
        if (value) Selected = Action == AppliedChoice ? Unpicked : Action;
        else if (!IsApplied) Selected = Unpicked;
        else if (RevertChoice is { } revert) { _queuingRevert = true; Selected = revert; }
        else { _cannotRevert = true; Selected = Unpicked; }
        SyncToggle(); NotifyPending();
    }
    private void SyncToggle()
    {
        _syncingToggle = true;
        ToggleOn = HasPendingChange ? !_pendingOff : IsApplied;
        _syncingToggle = false;
    }
    private void NotifyPending()
    {
        OnPropertyChanged(nameof(HasPendingChange)); OnPropertyChanged(nameof(StateLabel)); OnPropertyChanged(nameof(ChoiceStatus)); OnPropertyChanged(nameof(SimpleState)); OnPropertyChanged(nameof(StateText));
    }
    public TweakChoice Saved { get; private set; }
    public bool ChangesSaved => Saved.Id.Length > 0 && Selected != Saved;
    private TweakChoice Unpicked => IsSet(Saved.Id) ? Saved : Choices[0];
    public void Load(TweakChoice choice)
    {
        Saved = choice;
        _queuingRevert = AppliedChoice is not null && choice == RevertChoice && !IsSet(choice.Id) && (_resetIds.Contains(choice.Id) || IsOpposite(choice));
        Selected = choice;
        if (choice.Id.Length == 0 || IsSet(choice.Id) || _pendingOff) SettleAction();
    }
    private bool IsOpposite(TweakChoice choice) => _resetIds.Count == 0 && ActionChoices.Length == 2 && !Definition.Advanced && choice != _recommended;
    private void SettleAction()
    {
        if (_action == AppliedChoice || !_pendingOff && !IsSet(_action.Id)) return;
        _action = AppliedChoice ?? _recommended; _actionPicked = false;
        UpdatePicker(); OnPropertyChanged(nameof(Action)); OnPropertyChanged(nameof(ActionNote));
    }
    private TweakChoice? FindApplied(TweakSettingStatus? status)
    {
        if (status is not { Supported: true, Error: null }) return null;
        var configured = ActionChoices.Where(choice => (!_resetIds.Contains(choice.Id) || ActionChoices.All(other => _resetIds.Contains(other.Id))) && !_alreadyDefault.Contains(choice.Id) && status.ConfiguredChoices.Contains(choice.Id)).ToArray();
        return configured.FirstOrDefault(choice => choice == _selected && !IsOpposite(choice)) ?? configured.FirstOrDefault(choice => choice == _recommended) ?? (_resetIds.Count > 0 ? configured.FirstOrDefault() : null);
    }
    public WindowsTweakRow(TweakDefinition definition, IReadOnlyDictionary<string, TweakDefinition> definitions, Action<string> showSetting, Action? retry = null)
    {
        RetryCommand = new RelayCommand(() => retry?.Invoke());
        Definition = definition; Presentation = WindowsTweakPresentation.For(definition); _name = Presentation.Name ?? definition.Name;
        Alternatives = (definition.Alternatives ?? []).Where(definitions.ContainsKey).Select(id => new TweakAlternative(
            (WindowsTweakPresentation.For(definitions[id]).Name ?? definitions[id].Name) + (definitions[id].Options.SelectMany(option => option.Changes).FirstOrDefault()?.Address.Hive == "LocalMachine" ? " · Entire PC" : " · This user"),
            new RelayCommand(() => showSetting(id)))).ToArray();
        Choices = [new("", "Keep current"), .. definition.Options.Where(option => option.SameAs is null).Select(option => new TweakChoice(option.Id, DisplayChoice(WindowsTweakPresentation.Choice(definition, option))))];
        ActionChoices = Choices.Skip(1).ToArray();
        _pickerChoices = ActionChoices;
        _resetIds = definition.Options.Where(option => IsDefaultAction(option.Name) || IsDefaultAction(WindowsTweakPresentation.Choice(definition, option))).Select(option => option.Id).ToHashSet();
        _alreadyDefault = definition.Options.Where(option => Presentation.Defaults is { } defaults && option.Changes.Length > 0 && (option.Controls ?? []).Length == 0
            && option.Changes.All(change => change.Dword is { } number && defaults.TryGetValue(change.Address.ValueName!, out var value) && value.ValueKind == System.Text.Json.JsonValueKind.Number && value.TryGetUInt32(out var standard) && standard == number)).Select(option => option.Id).ToHashSet();
        _action = ActionChoices.FirstOrDefault(choice => !_resetIds.Contains(choice.Id) && !_alreadyDefault.Contains(choice.Id)) ?? ActionChoices.First();
        _recommended = _action;
        _selected = Saved = Choices[0];
    }
    public static bool ReadableName(string name) => name.Trim().Length > 0 && char.IsLetterOrDigit(name.Trim()[0]);
    public static string DisplayChoice(string name) => name is "Remove this override" or "Not configured" ? "Use Windows default" : name;
    public string ChoiceId(string optionId) => Definition.Options.FirstOrDefault(option => option.Id == optionId)?.SameAs ?? optionId;
    private static bool IsDefaultAction(string name) => name is "Remove this override" or "Windows default" or "Use Windows default" or "Not configured" or "source-default" or "Return to previous plan" or "Remove boot override";
    public void Reset()
    {
        _selected = Choices[0]; _action = _recommended;
        _actionPicked = _pendingOff = _queuingRevert = false;
        OnPropertyChanged(nameof(Selected)); OnPropertyChanged(nameof(Action)); OnPropertyChanged(nameof(ActionNote));
    }
    public void Observe(TweakSettingStatus? status, TweakContext? context = null)
    {
        _observed = status;
        if (context is not null) _context = context;
        OnPropertyChanged(nameof(Scope)); OnPropertyChanged(nameof(Context));
        AppliedChoice = FindApplied(status);
        _cannotRevert = false;
        if (IsSet(Selected.Id)) _pendingOff = false;
        if (Selected.Id.Length == 0) SettleAction();
        if (AppliedChoice is not null && Selected.Id.Length == 0 && _action != AppliedChoice) { _action = AppliedChoice; OnPropertyChanged(nameof(Action)); OnPropertyChanged(nameof(ActionNote)); }
        else if (AppliedChoice is null && Selected.Id.Length == 0 && !_actionPicked && _action == _recommended && OfferedHere is { } available && !available.Contains(_action.Id)
            && ActionChoices.FirstOrDefault(choice => available.Contains(choice.Id) && Definition.Options.Any(option => option.Id == choice.Id && option.Replaces == _action.Id)) is { } usable) { _action = usable; OnPropertyChanged(nameof(Action)); OnPropertyChanged(nameof(ActionNote)); }
        OnPropertyChanged(nameof(AppliedChoice)); OnPropertyChanged(nameof(IsApplied));
        Name = Presentation.Name ?? (status?.Controls?.FirstOrDefault() is { Address.Kind: "service", DisplayName: { } serviceName } && ReadableName(serviceName) ? serviceName : Definition.Name);
        Available = Choices.Length > 1 && status is { Supported: true, Error: null } && status.Controls?.Any(control => control.RestartPending) != true;
        Detail = status is null ? "Refresh to read this setting." : status.Controls?.Any(control => control.RestartPending) == true ? "Restart Windows to finish this feature change." : status.Error ?? status.Controls?.FirstOrDefault(control => control.NeedsRepair is not null)?.NeedsRepair ?? (status.Supported == false ? "Not available on this version of Windows." : "");
        if (Detail.Length == 0) Detail = string.Join("\n", (status?.Controls ?? []).Where(control => control.Address.Kind is "timer" or "download-blocker" or "firewall-profile").Select(control => control.DisplayName).Where(text => !string.IsNullOrWhiteSpace(text)));
        var unset = status is not null && status.Observations.All(read => read.Value is null) && (status.Controls ?? []).All(read => read.Value.ValueKind == System.Text.Json.JsonValueKind.Null);
        _onlyDefaultHere = context is not null && status is { Supported: true, Error: null } && unset && Definition.Options.Where(option => !_resetIds.Contains(option.Id)).ToArray() is { Length: > 0 } actions
            && actions.All(option => !TweakEngine.SupportsWindows(Definition, option, context));
        Current = status?.Error == TweakEngine.FeaturesPending ? "Checking…" : CouldNotCheck ? "Couldn't check" : status is null ? "Not read" : status.Error is not null || _onlyDefaultHere ? "Not available here"
            : unset ? "Not set"
            : status.ConfiguredChoices.Any(id => !HiddenHere(id)) ? string.Join(" / ", Choices.Where(choice => status.ConfiguredChoices.Contains(choice.Id) && !HiddenHere(choice.Id) && (!_resetIds.Contains(choice.Id) || AppliedChoice is null || choice == AppliedChoice)).Select(choice => choice.Name)) : "Custom value";
        if (Current.Length == 0) Current = "Unknown value";
        if (status is { Error: null, Controls: [var control] } && control.Address.Kind == "timer") Current = control.Value.GetBoolean() ? "Active" : "Stopped";
        if (status is { Error: null, ConfiguredChoices.Length: 0, Controls: [{ Address.Kind: "service" } service] } && ServiceState(service) is { } state) Current = state;
        if (status is { Error: null, ConfiguredChoices.Length: 0, Controls: [{ Address: { Kind: "filesystem", Property: "last-access" }, Value.ValueKind: System.Text.Json.JsonValueKind.Number } lastAccess] })
            Current = lastAccess.Value.GetInt32() switch { 2 => "Updated (Windows managed)", 3 => "Not updated (Windows managed)", _ => Current };
        if (status is { Error: null, ConfiguredChoices.Length: 0, Controls: [{ Address: { Kind: "defender", Property: "SubmitSamplesConsent" }, Value.ValueKind: System.Text.Json.JsonValueKind.Number } consent] })
            Current = SampleSubmission(consent.Value.GetInt32()) ?? Current;
        if (status is { Error: null, ConfiguredChoices.Length: 0, Controls: [{ Address.Kind: "mitigations", Value.ValueKind: System.Text.Json.JsonValueKind.Object } policy] } && MitigationFields(Definition) is { Length: > 0 } fields
            && fields.All(field => policy.Value.TryGetProperty(field, out var value) && (value.ValueKind == System.Text.Json.JsonValueKind.String && value.GetString() == "NOTSET" || value.ValueKind == System.Text.Json.JsonValueKind.False)) && NoRawPolicy(policy.Value)) Current = "Windows default";
        if (Current == "Custom value" && status is { Error: null } && Presentation.Defaults is { } defaults && WindowsDefault(status, defaults)) Current = "Windows default";
        if (Current == "Custom value" && status is { Error: null } && PerDevice && DevicesDiffer(status)) Current = "Varies by device";
        if (Current == "Custom value" && status is { Error: null, Controls: [{ Address.Kind: "network-adapter", Value.ValueKind: System.Text.Json.JsonValueKind.Object } adapter] } && AdapterFields(adapter) is { } protocols) Current = protocols;
        if (Current == "Custom value" && status is { Error: null, Controls: null or [] } && status.Observations is [var first, ..] found
            && found.All(read => read.Value is not null && TweakRead.SameValue(read.Value, first.Value)) && RegistryText(first.Value!) is { } value) Current = "Custom value: " + value;
        if (NeedsRepair) Current = "Needs repair";
        if (AppLog.Refusal(status?.Error) is { } refusal) Detail = refusal;
        else if (_onlyDefaultHere) Detail = "Not available on this version of Windows. You can still save it for later.";
        else if (Detail.Contains("Office installation", StringComparison.Ordinal)) Detail = "Office was not detected. You can save this choice before installing it.";
        else if (Detail.StartsWith("No choice applies", StringComparison.Ordinal)) Detail = "Not available on this version of Windows or this app. You can still save it for later.";
        else if (Detail.Contains("Win32 1060", StringComparison.Ordinal)) Detail = "This Windows service is not installed.";
        else if (Detail.Contains("Hard-linked file permissions", StringComparison.Ordinal)) Detail = "Windows links this file to other copies, so its permissions can't be changed safely here.";
        else if (Detail.Contains("0x80070002", StringComparison.Ordinal) && Definition.Options.SelectMany(option => option.Controls ?? []).Any(control => control.Address.Kind == "scheduled-task")) Detail = "This Windows task is not installed.";
        else if (IsNetwork && status?.Error is { } error && !error.Contains("is not available with this Windows version", StringComparison.Ordinal)) Detail = !error.Contains("couldn't load its PowerShell commands", StringComparison.Ordinal) && (error.Contains("adapter", StringComparison.OrdinalIgnoreCase) || error.Contains("devices expose", StringComparison.OrdinalIgnoreCase))
            ? "Your network adapter doesn't support this option. You can still save it for a compatible adapter." : "Couldn't read this setting from Windows. Select Refresh to try again.";
        OnPropertyChanged(nameof(Problem)); OnPropertyChanged(nameof(CouldNotCheck)); OnPropertyChanged(nameof(CanRetry)); OnPropertyChanged(nameof(UnavailableHere));
        UpdatePicker(); SyncToggle(); NotifyPending(); OnPropertyChanged(nameof(CanApplySelected));
    }
}
public sealed record WindowsProfileChoice(string Id, string Name)
{
    public override string ToString() => Name;
}

public partial class WindowsTweaksViewModel : ObservableObject
{
    private readonly List<WindowsTweakRow> _all = new();
    private readonly List<TweakChoice> _presets = new();
    private TweakCatalog? _catalog;
    private TweakInspection? _inspection;
    private WindowsTweakReview? _review;
    private bool _loading;
    private long _revision;
    private TweakRecovery? _recovery;
    private bool _reviewingRecovery;
    private TweakChoiceFile? _savedChoices;
    private TweakSelection[]? _reviewedChoices;
    private bool _restoringChoices;
    private bool _profileStays;
    private string _deferredDetail = "";
    private string? _focusedSetting;
    [ObservableProperty] private ObservableCollection<WindowsTweakRow> _rows = new();
    public TweakSection[] Sections { get; } = WindowsTweakPresentation.Sections();
    public ObservableCollection<TweakSection> ShownSections { get; }
    public ObservableCollection<string> Categories { get; } = new();
    public ObservableCollection<string> Sources { get; } = new();
    public ObservableCollection<WindowsProfileChoice> Profiles { get; } = new();
    public ObservableCollection<TweakChoice> Presets { get; } = new();
    public ObservableCollection<WindowsChangeRow> Changes { get; } = new();
    [ObservableProperty] private bool _showAdvanced = true;
    [ObservableProperty] private TweakSection? _selectedSection;
    [ObservableProperty] private string _search = "";
    [ObservableProperty] private string _category = "All groups";
    [ObservableProperty] private string _source = "All sources";
    [ObservableProperty] private string _profileId = WindowsTweakPresentation.DefaultProfileId;
    [ObservableProperty] private string _profileName = WindowsTweakPresentation.DefaultProfileName;
    private string[]? _profileIds;
    private bool _nameShown = true;
    [ObservableProperty] private WindowsProfileChoice? _selectedProfile;
    [ObservableProperty] private TweakChoice? _selectedPreset;
    [ObservableProperty] private bool _busy;
    [ObservableProperty] private bool _approved;
    [ObservableProperty] private bool _acceptedDataLoss;
    [ObservableProperty] private string _status = "Loading Windows settings…";
    [ObservableProperty] private string _staleNotice = "";
    [ObservableProperty] private string _detail = "";
    public TweakSection AllSettings => Sections[^1];
    public WindowsTweaksViewModel() { ShownSections = new(Sections); _selectedSection = Sections[0]; _selectedSection.IsSelected = true; }
    public const string FpsPresetId = "fps-boost";
    private TweakSelection[] FpsSelections => _catalog?.Presets.FirstOrDefault(preset => preset.Id == FpsPresetId)?.Selections ?? [];
    public bool ShowFpsPreset => _catalog is null || FpsSelections.Length > 0;
    public bool HasFpsPreset => !Busy && !HasPendingRecovery && FpsSelections.Length > 0;
    private int FpsChanges => FpsSelections.Count(selection => _all.Any(row => row.Id == selection.SettingId && row.WouldChange(selection.OptionId)));
    public bool CanShowFpsPreset => HasFpsPreset && CanStartReview && _inspection is not null && FpsChanges > 0;
    public string FpsPresetLabel => FpsChanges switch
    {
        0 when _catalog is null => "See the changes",
        0 => FpsSelections.Any(selection => _all.Any(row => row.Id == selection.SettingId && row.IsSet(selection.OptionId))) ? "Already set" : "Not available here",
        1 => "See 1 change",
        var count => "See the " + count + " changes",
    };
    private TweakPlan? InterruptedUndo => _reviewingRecovery && !CheckingRestart && _recovery?.Pending is { Plan: { Controls: { } controls } plan } pending
        ? plan with { Changes = [], Controls = controls with { Changes = controls.Changes.Take(pending.Attempted).Select(change => new ControlMutation(change.Before with { Value = change.After }, change.Before.Value)).ToArray() } } : null;
    public string SecurityWarning
    {
        get
        {
            var weakened = (_review?.Plan ?? InterruptedUndo) is { } plan ? _all.Where(row => WindowsTweakPresentation.Weakens(row.Definition, plan)).ToArray() : [];
            if (weakened.Length == 0) return "";
            var names = WindowsTweakPresentation.Protections(weakened.Select(row => row.Id));
            return "Turns off " + (names.Length == 1 ? names[0] : string.Join(", ", names[..^1]) + " and " + names[^1]) + ". Windows is less protected"
                + (weakened.Any(row => row.Id == WindowsTweakPresentation.HypervisorId) ? ", and Hyper-V, WSL 2, Windows Sandbox and Docker stop working" : "")
                + (Undoing || _reviewingRecovery ? "." : ". Undo puts it all back" + (weakened.Any(row => row.NeedsRestart) ? " after a restart." : "."));
        }
    }
    [RelayCommand]
    private void SelectFpsPreset()
    {
        if (!HasFpsPreset) return;
        SelectedSection = AllSettings;
        SelectedPreset = null;
        SelectedPreset = new(FpsPresetId, _catalog!.Presets.Single(preset => preset.Id == FpsPresetId).Name);
    }
    [RelayCommand]
    private Task ShowFpsPresetAsync()
    {
        if (!CanShowFpsPreset) return Task.CompletedTask;
        SelectFpsPreset();
        return Review(false);
    }
    public bool Searching => !string.IsNullOrWhiteSpace(Search);
    public string SectionTitle => Searching ? Rows.Count == 1 ? "1 result" : Rows.Count + " results" : (SelectedSection ?? AllSettings).Name;
    public string SearchHint => _all.Count(Listed) is > 0 and var count ? "Search " + count + " settings" : "Search settings";
    partial void OnSelectedSectionChanged(TweakSection? value)
    {
        foreach (var section in Sections) section.IsSelected = section == value;
        _focusedSetting = null; Search = ""; Category = "All groups"; UpdateTopics(); Filter(); FilterPresets("");
    }
    public bool CanRefresh => !Busy;
    public bool CanEdit => !Busy && !HasPendingRecovery;
    public bool CanReviewRecovery => !Busy && HasPendingRecovery;
    public bool CanApproveReview => !Busy && (!HasPendingRecovery || _reviewingRecovery);
    public bool ShowProfileName => !ProfileId.StartsWith("file-permissions-", StringComparison.Ordinal) && !ProfileId.StartsWith("restore-point-", StringComparison.Ordinal);
    private bool CanStartReview => !Busy && !_staleLoad && !HasPendingRecovery && _catalog is not null && !string.IsNullOrWhiteSpace(ProfileId);
    public bool CanReview => CanStartReview && _all.Any(row => row.Selected.Id.Length > 0 || _inspection is not null && Resaves(row));
    public bool CanApply => !Busy && (_review is not null || _reviewedChoices is not null || _reviewingRecovery && _recovery?.Pending is not null) && Approved && (!HasDataLoss || AcceptedDataLoss);
    public bool HasDataLoss => _review?.Plan.DataLoss.Length > 0;
    public string DataLossText => string.Join("\n", _review?.Plan.DataLoss ?? []);
    public bool HasPendingRecovery => _recovery?.Pending is not null;
    public bool CanPickReview => CanReview && (HasPicks || HasNewProfileName);
    public bool CanClear => CanEdit && (CanPickReview && HasNewProfileName || _all.Any(row => IsPick(row) && row.Selected != row.Saved));
    public bool CanRestore => !Busy && !HasPendingRecovery && _inspection is not null && (_inspection.State?.Profiles.Any(profile => profile.Id == UndoId) == true || _savedChoices?.Profiles.Any(profile => profile.Id == UndoId) == true);
    private bool Undoing => _review?.Plan.Restore == true;
    public bool HasValueChanges => Changes.Count > 0;
    public bool HasReview => _review is not null || _reviewedChoices is not null || _reviewingRecovery;
    public bool HasRows => Rows.Count > 0;
    public bool ShowEmpty => !Busy && _inspection is not null && !HasRows;
    public bool CheckingRestart => _recovery?.Pending is { Phase: "awaiting-restart" } pending && _recovery.State?.History.Any(item => item.OperationId == pending.Plan.OperationId) == true;
    public string ApplyLabel => _reviewingRecovery ? CheckingRestart ? "Check after restart" : "Undo interrupted changes" : _reviewedChoices is { Length: 0 } && (_review is null || HasValueChanges && !ChangesWindows) ? "Remove saved choices" : _restoringChoices ? "Undo changes" : _review is null && _reviewedChoices is not null ? DropsOnly ? "Save profile" : "Save choices" : _review is not null && !ChangesWindows ? "Save profile" : _review?.Plan.Restore == true ? "Undo changes" : "Apply changes";
    public string SelectionText => Picks.Count() switch { 0 => CanPickReview ? "Profile not saved" : "No changes picked", 1 => "1 change picked", var count => count + " changes picked" };
    partial void OnShowAdvancedChanged(bool value)
    {
        foreach (var row in _all) row.ShowDetails = value;
        if (!value && !Busy && !HasReview) LeaveUndoOnlyProfile();
        if (!value) { Source = "All sources"; Category = "All groups"; }
        Filter(); Notify();
        if (!HasReview && (Status is "Profile name changed" or "Profile not saved" || Status.EndsWith(" picked", StringComparison.Ordinal))) Status = SelectionText;
    }
    partial void OnSearchChanged(string value) { _focusedSetting = null; Filter(); }
    partial void OnCategoryChanged(string value) { _focusedSetting = null; Filter(); }
    partial void OnSourceChanged(string value) { _focusedSetting = null; Filter(); }
    partial void OnBusyChanged(bool value)
    {
        Notify();
        if (!value && _revalidatePending) { _revalidatePending = false; _ = RevalidateAsync(); }
    }
    private bool _revalidatePending;
    public async Task WaitForLoadAsync()
    {
        while (_refresh is { IsCompleted: false }) await _refresh;
    }
    partial void OnApprovedChanged(bool value) => Notify();
    partial void OnAcceptedDataLossChanged(bool value) => Notify();
    private void ShowName()
    {
        if (!ShowProfileName) return;
        ProfileName = WindowsTweakPresentation.ProfileName(ProfileId, _profileIds);
        _nameShown = true;
    }
    private string NameProfile(string message) => message.Replace("\"" + WindowsTweakPresentation.DefaultProfileId + "\"", "\"" + WindowsTweakPresentation.ProfileName(WindowsTweakPresentation.DefaultProfileId, _profileIds) + "\"");
    partial void OnProfileNameChanged(string value)
    {
        _nameShown = false;
        ProfileId = WindowsTweakPresentation.ProfileId(value, _profileIds);
    }
    partial void OnProfileIdChanged(string value)
    {
        if (WindowsTweakPresentation.ProfileId(ProfileName, _profileIds) != value) ShowName();
        if (!_loading && ShowProfileName) _changedProfile = null;
        Invalidate();
        if (!_loading) SetSelectionStatus("Profile name changed");
        if (SelectedProfile is { } listed && listed.Id != value.Trim()) SelectedProfile = null;
    }
    partial void OnSelectedProfileChanged(WindowsProfileChoice? value)
    {
        if (_loading || value is null || !CanEdit) return;
        ProfileId = value.Id;
        ShowName();
        if (ShowProfileName)
        {
            _changedProfile = null;
            LoadProfile();
            foreach (var row in _all) _userRows.Add(row.Id);
        }
        _userPicked = true;
        Filter();
        SetSelectionStatus("Profile loaded");
    }
    partial void OnSelectedPresetChanged(TweakChoice? value)
    {
        if (_loading || value is null || _catalog is null || !CanEdit) return;
        var preset = _catalog.Presets.Single(item => item.Id == value.Id);
        var available = preset.Selections.Where(selection => _all.Any(row => row.Id == selection.SettingId && row.Choices.Any(choice => choice.Id == selection.OptionId))).ToArray();
        var conflicts = available.GroupBy(selection => selection.SettingId).Where(group => group.Select(selection => selection.OptionId).Distinct().Count() > 1).ToArray();
        if (conflicts.Length > 0) { Status = "This preset has conflicting settings"; Detail = string.Join(", ", conflicts.Select(group => _all.Single(row => row.Id == group.Key).Name)) + ". Choose these settings individually."; return; }
        _loading = true;
        foreach (var selection in available)
        {
            var row = _all.Single(item => item.Id == selection.SettingId);
            row.Selected = row.Choices.FirstOrDefault(choice => choice.Id == selection.OptionId) ?? row.Choices[0];
            _userRows.Add(row.Id);
        }
        _loading = false; _userPicked = true; Invalidate(); Notify(); Filter();
        SetSelectionStatus(SelectionText);
    }
    private long _loadedGeneration = -2;
    private long _loadedTicks;
    private long? _quietRevision;
    private int _loadVersion;
    private Task? _refresh;
    private bool Resaves(WindowsTweakRow row) => row.ChangesSaved && ProfileId.Trim() == _profileLoaded;
    private bool IsPick(WindowsTweakRow row) => row.HasPendingChange || Resaves(row);
    private bool HasPicks => _all.Any(IsPick);
    private bool DropsOnly => _all.Any(Resaves) && _all.All(row => row.Selected.Id.Length == 0 || row.Selected == row.Saved);
    private IEnumerable<WindowsTweakRow> Picks => _all.Where(DropsOnly ? Resaves : IsPick);
    private bool HasNewProfileName => ShowAdvanced && ShowProfileName && ProfileId.Trim() != _profileLoaded;
    public bool HasPendingChanges => HasUserWork;
    private bool _userPicked;
    private readonly HashSet<string> _userRows = new(StringComparer.Ordinal);
    private bool HasUserWork => _userPicked || HasReview;
    private bool KeepsRows => HasReview || HasPicks || !ShowProfileName;
    public async Task RevalidateAsync()
    {
        while (_refresh is { IsCompleted: false }) await _refresh;
        if (_loadedGeneration == -2 || DataGeneration.Changing || DataGeneration.IsCurrent(_loadedGeneration)) return;
        if (Busy) { _revalidatePending = true; return; }
        if (HasUserWork) NoteChanged();
        else await LoadAsync(fresh: true);
    }
    private void NoteChanged() => StaleNotice = "Windows settings changed outside this app. Refresh to reload. This clears your picks.";
    public async Task ShowAsync()
    {
        if (_loadedGeneration == -2) { await LoadAsync(fresh: false); return; }
        if (_focusedSetting is not null) { _focusedSetting = null; Search = ""; Filter(); }
        if (Busy) return;
        if (!DataGeneration.IsCurrent(_loadedGeneration))
        {
            if (HasUserWork) NoteChanged();
            else await LoadAsync(fresh: true);
        }
        else if (_refresh is { IsCompleted: false }) return;
        else if (_quietRevision is not null) await (_refresh = RefreshQuietlyAsync(null));
        else if (Environment.TickCount64 - _loadedTicks > 60000 && !KeepsRows) await (_refresh = RefreshStatusAsync());
    }
    private async Task RefreshStatusAsync(bool quiet = false)
    {
        var version = _loadVersion;
        var generation = DataGeneration.Changing ? -1 : DataGeneration.Current;
        TweakRecovery recovery; TweakInspection inspection;
        try
        {
            var recoveryRead = App.Operations.ReadWindowsRecoveryAsync(true);
            var inspectionRead = App.Operations.ReadWindowsTweaksAsync(true, streamed: false);
            try { recovery = await recoveryRead; }
            finally { _ = inspectionRead.ContinueWith(task => task.Exception, TaskScheduler.Default); }
            inspection = await inspectionRead;
        }
        catch (Exception error) { AppLog.Write("windows-settings", "Background status refresh failed: " + error.Message); _loadedTicks = Environment.TickCount64; return; }
        if (version != _loadVersion || generation != DataGeneration.Current || DataGeneration.Changing || (!quiet && (Busy || KeepsRows)) || _catalog is null) return;
        var statuses = new Dictionary<string, TweakSettingStatus>(StringComparer.Ordinal);
        foreach (var item in inspection.Settings) if (!statuses.TryAdd(item.Id, item)) return;
        var selection = SelectionText;
        ShowStatuses(recovery, inspection, statuses, generation, keepPicks: quiet && (Busy || _quietRevision != _revision));
        if (!quiet || HasPendingRecovery) SetLoadedStatus(inspection);
        else if (Status == selection) SetSelectionStatus(SelectionText);
        OnPropertyChanged(nameof(HasPendingRecovery)); Notify();
    }
    private void ShowStatuses(TweakRecovery recovery, TweakInspection inspection, Dictionary<string, TweakSettingStatus> statuses, long generation, bool keepPicks = false)
    {
        _loading = true;
        _recovery = recovery; _inspection = inspection; _profileIds = WindowsTweakPresentation.ProfileIds(_savedChoices, recovery);
        foreach (var row in _all) row.Observe(statuses.GetValueOrDefault(row.Id), inspection.Context);
        if (!keepPicks) { FillProfiles(inspection.State); LoadProfile(); }
        _loading = false;
        Filter();
        _loadedGeneration = generation; _loadedTicks = Environment.TickCount64; _quietRevision = null;
    }
    private void FillProfiles(TweakState? state)
    {
        SelectedProfile = null; Profiles.Clear();
        var owned = WindowsTweakPresentation.OwnedPaths(state);
        foreach (var profile in state?.Profiles ?? [])
        {
            var targets = profile.Controls?.Select(claim => claim.Target);
            var path = WindowsTweakPresentation.OwnedPaths(targets).FirstOrDefault();
            Profiles.Add(new(profile.Id, WindowsTweakPresentation.ProfileName(profile.Id, _profileIds, targets) + (path is null ? "" : " · " + WindowsTweakPresentation.Folder(path, owned))));
        }
        foreach (var profile in (_savedChoices?.Profiles ?? []).Where(profile => Profiles.All(existing => existing.Id != profile.Id))) Profiles.Add(new(profile.Id, WindowsTweakPresentation.ProfileName(profile.Id, _profileIds) + " · saved choices"));
        ProfileId = WindowsTweakPresentation.ProfileId(ProfileId, _profileIds); _profileLoaded = WindowsTweakPresentation.ProfileId(_profileLoaded, _profileIds);
        if (_nameShown || WindowsTweakPresentation.ProfileId(ProfileName, _profileIds) != ProfileId) ShowName();
    }
    [RelayCommand]
    private Task RefreshAsync() => LoadAsync(fresh: true);
    private Task LoadAsync(bool fresh) => Busy ? Task.CompletedTask : _refresh = LoadCoreAsync(fresh);
    private (TweakInspection Inspection, long Generation)? _partial;
    private bool _rowsReady;
    private void ShowPartial(TweakInspection partial, long generation, int version)
    {
        if (version != _loadVersion || !Busy || _inspection is not null || !DataGeneration.IsCurrent(generation)) return;
        _partial = (partial, generation);
        if (!_rowsReady) return;
        var statuses = new Dictionary<string, TweakSettingStatus>(StringComparer.Ordinal);
        foreach (var item in partial.Settings) if (!statuses.TryAdd(item.Id, item)) return;
        _loading = true;
        foreach (var row in _all) row.Observe(statuses.GetValueOrDefault(row.Id), partial.Context);
        _loading = false;
        Status = "Still checking Windows features";
        Detail = "";
    }
    private bool _staleLoad;
    private async Task LoadCoreAsync(bool fresh)
    {
        for (var attempt = 0; attempt < 3; attempt++)
        {
            _staleLoad = false;
            await LoadOnceAsync(fresh || attempt > 0);
            if (_loadedGeneration != -1 || _inspection is null) break;
            _staleLoad = true;
            if (DataGeneration.Changing)
            {
                Status = "Windows settings changed while loading";
                Detail = "They'll reload when the change finishes. Review changes unlocks after that.";
                break;
            }
            if (attempt == 2)
            {
                Status = "Windows settings kept changing while loading";
                Detail = "Select Refresh to try again. Review changes unlocks once loading finishes.";
            }
        }
        Notify();
    }
    private async Task LoadOnceAsync(bool fresh)
    {
        Busy = true; _inspection = null; _profileIds = null; StaleNotice = ""; _userPicked = false; _userRows.Clear(); Invalidate(); _loadVersion++;
        var version = _loadVersion; _partial = null; _rowsReady = false;
        var context = SynchronizationContext.Current;
        void OnPartial(TweakInspection partial, long partialGeneration)
        {
            if (context is null) ShowPartial(partial, partialGeneration, version);
            else context.Post(_ => ShowPartial(partial, partialGeneration, version), null);
        }
        App.Operations.WindowsTweaksPartial += OnPartial;
        var generation = DataGeneration.Changing ? -1 : DataGeneration.Current;
        var catalogRead = App.Operations.ReadWindowsTweakCatalogAsync(fresh);
        var choicesRead = App.Operations.ReadWindowsChoicesAsync();
        var recoveryRead = App.Operations.ReadWindowsRecoveryAsync(fresh);
        var inspectionRead = App.Operations.ReadWindowsTweaksAsync(fresh);
        try
        {
            var catalog = await catalogRead;
            _catalog = catalog.Catalog;
            foreach (var row in _all) row.PropertyChanged -= RowChanged;
            _all.Clear();
            var definitions = _catalog.Settings.ToDictionary(definition => definition.Id);
            foreach (var definition in _catalog.Settings)
            {
                var row = new WindowsTweakRow(definition, definitions, id =>
                {
                    ShowAdvanced = true;
                    SelectedSection = Sections.Single(section => section.Id == WindowsTweakPresentation.For(definitions[id]).Section);
                    Category = "All groups"; Source = "All sources"; Search = WindowsTweakPresentation.For(definitions[id]).Name ?? definitions[id].Name;
                    _focusedSetting = id; Filter();
                }, () => _ = RefreshAsync());
                row.ShowDetails = ShowAdvanced; row.PropertyChanged += RowChanged; _all.Add(row);
            }
            Filter();
            UpdateSections();
            _rowsReady = true;
            if ((_partial ?? App.Operations.PendingWindowsTweaks) is { } early) ShowPartial(early.Inspection, early.Generation, version);
            _savedChoices = await choicesRead;
            _recovery = await recoveryRead;
            _profileIds = WindowsTweakPresentation.ProfileIds(_savedChoices, _recovery);
            OnPropertyChanged(nameof(HasPendingRecovery));
            var inspection = await inspectionRead;
            _loading = true;
            _inspection = inspection;
            var statuses = new Dictionary<string, TweakSettingStatus>(StringComparer.Ordinal);
            foreach (var item in inspection.Settings) if (!statuses.TryAdd(item.Id, item)) throw new InvalidOperationException("Sequence contains more than one matching element");
            foreach (var row in _all) row.Observe(statuses.GetValueOrDefault(row.Id), inspection.Context);
            UpdateTopics();
            Fill(Sources, "All sources", _all.SelectMany(row => row.Definition.Sources.Select(source => source.Product)));
            if (!Categories.Contains(Category)) Category = "All groups";
            if (!Sources.Contains(Source)) Source = "All sources";
            OnPropertyChanged(nameof(Category)); OnPropertyChanged(nameof(Source));
            FillProfiles(inspection.State);
            _presets.Clear(); foreach (var preset in _catalog.Presets.Where(preset => !ControlPlanning.HiddenPresets.Contains(preset.Id))) _presets.Add(new(preset.Id, preset.Name));
            FilterPresets("");
            SelectedPreset = null; _loading = false;
            LoadProfile(); Filter();
            SetLoadedStatus(inspection);
            _loadedGeneration = generation == DataGeneration.Current ? generation : -1; _loadedTicks = Environment.TickCount64; _quietRevision = null;
        }
        catch (Exception error)
        {
            _ = Task.WhenAll(catalogRead, choicesRead, recoveryRead, inspectionRead).ContinueWith(task => task.Exception, TaskScheduler.Default);
            try { _profileIds = WindowsTweakPresentation.ProfileIds(await choicesRead, await recoveryRead); } catch (Exception) { _profileIds = null; }
            _loadedGeneration = -1; _inspection = null; _loading = true; foreach (var row in _all) row.Observe(null); FillProfiles(_recovery?.State); LoadProfile(); Filter(); Status = "Couldn't load Windows settings. Select Refresh to try again."; Detail = error.Message;
        }
        finally { App.Operations.WindowsTweaksPartial -= OnPartial; _partial = null; _loading = false; Busy = false; }
    }
    private static void Fill(ObservableCollection<string> target, string first, IEnumerable<string> values)
    {
        target.Clear(); target.Add(first); foreach (var value in values.Distinct().Order(StringComparer.OrdinalIgnoreCase)) target.Add(value);
    }
    private string _profileLoaded = WindowsTweakPresentation.DefaultProfileId;
    private string? _changedProfile;
    private string UndoId => ShowProfileName && _changedProfile is not null ? _changedProfile : ProfileId.Trim();
    private void ShowLoadedProfile()
    {
        if (ProfileId.Trim() == _profileLoaded) return;
        _loading = true; SelectedProfile = null; ProfileId = _profileLoaded; _loading = false;
    }
    private void LeaveUndoOnlyProfile()
    {
        if (!ShowProfileName || string.IsNullOrWhiteSpace(ProfileId)) ShowLoadedProfile();
    }
    private void LeaveUnchosenProfile()
    {
        if (!ShowAdvanced || SelectedProfile?.Id != ProfileId) LeaveUndoOnlyProfile();
    }
    private void LoadProfile()
    {
        if (_inspection is not null && _inspection.State?.Profiles.Any(profile => profile.Id == _changedProfile) != true) _changedProfile = null;
        if (!ShowAdvanced || !ShowProfileName) LeaveUndoOnlyProfile();
        _loading = true; if (!string.IsNullOrWhiteSpace(ProfileId)) _profileLoaded = ProfileId.Trim();
        var selected = _savedChoices?.Profiles.SingleOrDefault(profile => profile.Id == _profileLoaded)?.Selections ?? _inspection?.State?.Profiles.SingleOrDefault(profile => profile.Id == _profileLoaded)?.Selections ?? [];
        foreach (var row in _all) row.Load(row.Choices.FirstOrDefault(choice => selected.Any(item => item.SettingId == row.Id && row.ChoiceId(item.OptionId) == choice.Id)) ?? row.Choices[0]);
        _loading = false; Invalidate(); Notify();
    }
    private void RowChanged(object? sender, PropertyChangedEventArgs args)
    {
        if (_loading || HasPendingRecovery || args.PropertyName is not (nameof(WindowsTweakRow.Selected) or nameof(WindowsTweakRow.HasPendingChange))) return;
        if (args.PropertyName == nameof(WindowsTweakRow.HasPendingChange)) { Notify(); if (!HasReview) SetSelectionStatus(SelectionText); return; }
        _userPicked = true;
        if (sender is WindowsTweakRow row) _userRows.Add(row.Id);
        Invalidate();
    }
    private void SetSelectionStatus(string status)
    {
        if (HasPendingRecovery || _inspection is null) return;
        Status = status;
        Detail = "";
    }
    private void UpdateSections()
    {
        var picks = Picks.ToArray();
        foreach (var section in Sections)
            section.SelectedCount = picks.Count(row => section.Id == "all" || row.SectionId == section.Id);
    }
    private void UpdateTopics()
    {
        var selected = Category;
        Fill(Categories, "All groups", _all.Where(row => SelectedSection?.Id is null or "all" || row.SectionId == SelectedSection.Id).Select(row => row.Topic));
        Category = Categories.Contains(selected) ? selected : "All groups";
        OnPropertyChanged(nameof(Category));
    }
    [RelayCommand]
    private void ClearSelection()
    {
        if (!CanEdit) return;
        _loading = true; SelectedPreset = null; _loading = false; _userRows.Clear(); _userPicked = false; Invalidate();
        if (StaleNotice.Length > 0 && !DataGeneration.Changing && !DataGeneration.IsCurrent(_loadedGeneration)) { _ = LoadAsync(fresh: true); return; }
        LeaveUndoOnlyProfile(); LoadProfile();
        SetSelectionStatus(SelectionText);
    }
    [RelayCommand]
    private void CloseReview()
    {
        if (Busy || !HasReview) return;
        Invalidate();
        LeaveUnchosenProfile();
        if (_inspection is { } inspection) SetLoadedStatus(inspection);
    }
    [RelayCommand] private Task ReviewAsync() => Review(false);
    [RelayCommand] private Task ReviewRestoreAsync() => Review(true);
    private async Task Review(bool restore)
    {
        if (restore ? !CanRestore : !CanReview) return;
        if (restore) ProfileId = UndoId; else LeaveUndoOnlyProfile();
        ShowName();
        Busy = true; Invalidate();
        var revision = _revision;
        try
        {
            var state = _inspection?.State;
            Func<WindowsTweakRow, string> choice = row => row.Selected.Id, before = row => row.Saved.Id;
            if (!DataGeneration.IsCurrent(_loadedGeneration))
            {
                state = (await App.Operations.ReadWindowsRecoveryAsync(true)).State;
                var saved = await App.Operations.ReadWindowsChoicesAsync();
                if (revision != _revision) return;
                _savedChoices = saved;
                var profile = saved?.Profiles.SingleOrDefault(item => item.Id == _profileLoaded)?.Selections ?? state?.Profiles.SingleOrDefault(item => item.Id == _profileLoaded)?.Selections ?? [];
                before = row => profile.FirstOrDefault(item => item.SettingId == row.Id)?.OptionId ?? "";
                choice = row => _userRows.Contains(row.Id) && row.Selected != row.Saved ? row.Selected.Id : before(row);
            }
            if (revision != _revision) return;
            var chosen = _all.Select(row => (Row: row, Id: choice(row))).Where(item => item.Id.Length > 0).ToArray();
            var selections = restore ? Array.Empty<TweakSelection>() : chosen.Select(item => new TweakSelection(item.Row.Id, item.Id)).ToArray();
            var resaved = restore ? [] : _all.Where(row => choice(row) == row.Selected.Id && Resaves(row)).ToArray();
            var dropped = resaved.Where(row => row.Selected.Id.Length == 0).ToArray();
            if (!restore && selections.Length + dropped.Length == 0) return;
            var dropping = !restore && DropsOnly;
            var selectedReady = restore ? selections : dropping ? [] : chosen.Where(item => item.Row.CanApplyChoice(item.Id)).Select(item => new TweakSelection(item.Row.Id, item.Id)).ToArray();
            var owned = state?.Profiles.SingleOrDefault(profile => profile.Id == ProfileId.Trim())?.Selections;
            bool Released(TweakSelection selection) => dropped.Any(row => row.Id == selection.SettingId && row.CanApplyChoice(selection.OptionId) && !row.IsSet(selection.OptionId));
            _restoringChoices = restore;
            _profileStays = owned is not null;
            var retained = restore ? Array.Empty<TweakSelection>() : (owned ?? [])
                .Where(selection =>
                {
                    if (Released(selection) || selectedReady.Any(selected => selected.SettingId == selection.SettingId)) return false;
                    var definition = _catalog!.Settings.SingleOrDefault(item => item.Id == selection.SettingId);
                    if (definition is null) return false;
                    var option = definition.Options.SingleOrDefault(item => item.Id == selection.OptionId);
                    return option is null || _inspection is null || TweakEngine.SupportsWindows(definition, option, _inspection.Context);
                }).ToArray();
            var ready = selectedReady.Concat(retained).ToArray();
            var deferred = restore || dropping ? Array.Empty<WindowsTweakRow>() : chosen.Where(item => !ready.Contains(new TweakSelection(item.Row.Id, item.Id))).Select(item => item.Row).ToArray();
            _deferredDetail = string.Join("\n", deferred.Select(row => row.Name + ": " + (row.Detail.Length == 0 ? "This choice needs a matching Windows or app version." : row.Detail)));
            _reviewedChoices = selections;
            void ReviewChoices()
            {
                AddResaved(resaved, before);
                Status = HasValueChanges ? ReviewCount : restore ? "Remove this saved profile" : "Save the selected choices";
                Detail = selections.Length == 0 ? "Only this profile's saved choices will be removed." : dropping ? "" : "These choices will be saved without changing Windows until this PC supports them and you apply them.\n" + _deferredDetail;
                Notify();
            }
            if (dropping ? owned?.Any(Released) != true : ready.Length == 0 && (restore ? owned is null : owned is not { Length: > 0 } || !owned.All(Released))) { ReviewChoices(); return; }
            WindowsTweakReview review;
            try { review = await App.Operations.PreviewWindowsTweaksAsync(ProfileId.Trim(), ready); }
            catch (Exception error) when (!restore)
            {
                if (revision != _revision) return;
                AddResaved(resaved, before);
                Status = "Couldn't review Windows changes";
                Detail = "You can still " + (selections.Length == 0 ? "remove the saved choices" : "save these choices") + ", but no Windows settings will change.\n" + NameProfile(error.Message);
                Notify(); return;
            }
            if (revision != _revision) return;
            if (dropping && !Spares(state!, review.Plan, dropped)) { ReviewChoices(); Detail = (Detail + "\n" + StaysNote(state!, review.Plan, dropped)).Trim('\n'); return; }
            _review = review;
            _profileStays = review.Plan.Profiles.Any(profile => profile.Id == review.Plan.ProfileId);
            var profiles = (state?.Profiles ?? []).Concat(_review.Plan.Profiles).ToArray();
            AddValueChanges(_review.Plan.Changes, profiles);
            AddNativeChanges(_review.Plan.Controls?.Changes ?? [], profiles);
            AddResaved(resaved, before);
            Status = HasValueChanges ? ReviewCount : "Selected values already match";
            Detail = Undoing && state?.Profiles.Length > 1 ? "Shared settings stay active while another profile needs them." : "";
            if (deferred.Length > 0) Detail += "\n" + deferred.Length + " choices will be saved with requirements pending:\n" + _deferredDetail;
            foreach (var name in _review.Plan.Skipped) Detail += "\n" + name + " is not supported on this Windows build or edition.";
            if (_review.Plan.LeftAsChanged.Length > 0)
            {
                if (Changes.Count == 0) Status = "Windows already changed these settings";
                Detail += "\nWindows or another app changed or removed these, or they could not be read, so they stay as they are now:\n" + string.Join("\n", _review.Plan.LeftAsChanged.Select(SettingName).Distinct());
            }
            Detail = Detail.TrimStart('\n');
        }
        catch (Exception error) { Invalidate(); LeaveUnchosenProfile(); Status = "Couldn't prepare these changes. Select Refresh and try again."; Detail = NameProfile(error.Message); }
        finally { Busy = false; }
    }
    private static string FinishNote(WindowsTweakRow[] changed) => changed.Any(row => row.NeedsRestart) ? "Restart Windows to finish."
        : changed.Any(row => row.Definition.Refresh is "sign-out" or "new-windows-or-sign-out" or "Next sign-in or sign-out." or "Sign out or restart Explorer as required by target build.") ? "Sign out to finish."
        : changed.Any(row => row.Refresh.Length > 0) ? "Reopen any open apps to finish." : "";
    [RelayCommand]
    private async Task ApplyAsync()
    {
        if (!CanApply) return;
        Busy = true;
        var choicesSaved = false;
        var windowsApplied = false;
        var restoring = _restoringChoices;
        var undoing = Undoing;
        var removing = _reviewedChoices is { Length: 0 };
        var recovering = _reviewingRecovery;
        var changed = recovering ? _changedProfile : _review?.Plan.ProfileId;
        var before = DataGeneration.Snapshot();
        var own = DataGeneration.BeginOwn();
        try
        {
            var choiceOnly = _review is null;
            var deferred = _deferredDetail;
            var finish = FinishNote(_all.Where(row => Changes.Any(change => !change.SavedOnly && change.SettingId == row.Id)).ToArray());
            TweakApplyResult? result = null;
            using (RunningChanges.Begin())
            {
                if (recovering)
                {
                    await App.Operations.RecoverWindowsTweaksAsync(_recovery!.PendingHash!, _recovery.Pending!.Plan.Controls?.Scripted == true);
                }
                else
                {
                    TweakChoiceKept? kept = null;
                    async Task SaveChoicesAsync()
                    {
                        (_savedChoices, kept) = await App.Operations.SaveWindowsChoicesKeepingAsync(_catalog!, ProfileId.Trim(), _reviewedChoices!, _savedChoices?.Revision, _profileStays);
                        choicesSaved = true;
                    }
                    var saving = !restoring && _reviewedChoices is not null;
                    if (_review is null) { if (saving) await SaveChoicesAsync(); }
                    else
                    {
                        try { result = await App.Operations.ApplyWindowsTweaksAsync(_review, AcceptedDataLoss, saving ? SaveChoicesAsync : null); }
                        catch (Exception error) when (choicesSaved && AppLog.Refusal(error.Message) is not null)
                        {
                            choicesSaved = false;
                            bool putBack;
                            try { putBack = await App.Operations.PutBackWindowsChoicesAsync(kept!); }
                            catch (Exception failure) { throw new InvalidOperationException(error.Message + "\nThe choices this Apply saved could not be put back: " + failure.Message, error); }
                            if (!putBack) throw new InvalidOperationException(error.Message + "\nThe choices this Apply saved were not put back, because another window changed the saved choices in the meantime.", error);
                            throw;
                        }
                        windowsApplied = true;
                    }
                    if (restoring && _reviewedChoices is not null) _savedChoices = await App.Operations.SaveWindowsChoicesAsync(_catalog!, ProfileId.Trim(), _reviewedChoices, _savedChoices?.Revision);
                }
            }
            if (recovering) { Invalidate(); Busy = false; await RefreshAsync(); await WaitForLoadAsync(); return; }
            var ids = ChangedIds();
            AcceptOwn(before, own); _changedProfile = changed; Invalidate();
            var quick = await TryRefreshChangedAsync(ids);
            if (!quick) { _inspection = null; Busy = false; await RefreshAsync(); await WaitForLoadAsync(); }
            if (_inspection is null) { Status = "Changes applied, but couldn't reload the list. Select Refresh to see current values."; return; }
            Status = choiceOnly ? removing ? "Saved choices removed" : "Choices saved" : result!.Changed ? undoing ? "Windows settings undone" : "Windows settings saved" : removing ? "Saved choices removed" : "Profile saved";
            Detail = choiceOnly ? "No Windows settings were changed.\n" + deferred : result!.State.Notices.Length > 0 ? string.Join("\n", result.State.Notices) : deferred.Length > 0 ? "Applied the reviewed Windows changes. These saved choices still need their requirements:\n" + deferred : finish;
            if (quick) { Busy = false; _quietRevision = _revision; _refresh = RefreshQuietlyAsync(_refresh); }
        }
        catch (Exception error)
        {
            Invalidate(); Busy = false; await RefreshAsync(); await WaitForLoadAsync();
            if (_inspection?.State?.Profiles.Any(profile => profile.Id == changed) == true) { _changedProfile = changed; Notify(); }
            Status = windowsApplied ? restoring ? "Windows settings restored; saved choices need attention" : "Windows settings applied; saved choices need attention"
                : choicesSaved ? "Choices saved; Windows changes were not confirmed" : "Couldn't confirm these changes";
            Detail = NameProfile(error.Message) + (HasPendingRecovery ? "\nReview the interrupted change before making more changes." : "");
        }
        finally { DataGeneration.EndOwn(); Busy = false; }
    }
    [RelayCommand]
    private void ReviewRecovery()
    {
        if (!CanReviewRecovery || _recovery?.Pending is not { } pending) return;
        Invalidate(); _reviewingRecovery = true;
        if (!CheckingRestart) AddNativeChanges(pending.Plan.Controls!.Changes.Take(pending.Attempted).Select(change =>
        {
            var written = change.Before.Address.PerDevice && change.Before.Value.ValueKind == System.Text.Json.JsonValueKind.Object ? change.Fields : null;
            var shown = written is null ? change : new ControlMutation(change.Before with { Value = ControlValues.Pick(change.Before.Value, written.Contains) }, ControlValues.Pick(change.After, written.Contains));
            return new ControlMutation(shown.Before with { Value = shown.After }, shown.Before.Value);
        }), [.. _recovery.State?.Profiles ?? [], .. pending.Plan.Profiles]);
        Status = CheckingRestart ? "Check Windows feature changes after restarting" : "Review the interrupted change";
        Detail = CheckingRestart ? "Restart Windows first, then check that the Windows feature changes finished." : "Only settings from the interrupted change will be undone. Newer changes stay as they are.";
        Notify();
    }
    public const string OwnershipRefresh = "Re-take ownership (no value change)";
    private void AddNativeChange(ControlMutation change, IEnumerable<TweakProfile> profiles)
    {
        var read = change.Before;
        var claims = profiles.SelectMany(profile => profile.Controls ?? []).Where(claim => claim.Target.Id == read.Id).ToArray();
        var claimed = claims.Length > 0;
        var path = WindowsTweakPresentation.OwnedPaths([read]).FirstOrDefault();
        var file = path is null ? null : WindowsTweakPresentation.ProfileName("", null, [read]);
        var folder = path is null ? null : WindowsTweakPresentation.Folder(path, WindowsTweakPresentation.OwnedPaths(_inspection?.State ?? _recovery?.State));
        var rows = claimed ? RowsOf(claims.Select(claim => claim.SettingId))
            : _all.Where(row => ControlsFor(row.Definition, read.Address, false).Any()).ToArray();
        if (ControlValues.Equal(read.Value, change.After))
        {
            var owner = rows.FirstOrDefault(row => row.Definition.Options.All(option => (option.Controls ?? []).All(control => control.Address == read.Address))) ?? rows.FirstOrDefault();
            var current = owner is null ? null : ControlChoice(owner, read, read.Value, claims.Where(claim => claim.SettingId == owner.Id).Select(claim => claim.OptionId).ToArray(), claimed);
            AddChange(owner?.Id, file ?? owner?.Name ?? read.DisplayName ?? read.Address.Target, current ?? (owner is null ? DescribeControl(read.Address, read.Value) : ControlFallback(owner, read, read.Value, claimed)), read.NeedsRepair is null ? OwnershipRefresh : "Needs repair", path ?? owner?.Scope ?? "Entire PC", folder);
            return;
        }
        var shown = false;
        foreach (var row in WithCovered(rows, option => option.Controls ?? [], control => control.Address == read.Address))
        {
            var chosen = claims.Where(claim => claim.SettingId == row.Id).Select(claim => claim.OptionId).ToArray();
            var before = ControlChoice(row, read, read.Value, Undoing ? chosen : [], claimed);
            var after = ControlChoice(row, read, change.After, Undoing ? [] : chosen, claimed);
            if (before is null && after is null || before == after) continue;
            AddChange(row.Id, row.Name, before ?? ControlFallback(row, read, read.Value, claimed), after ?? ControlFallback(row, read, change.After, claimed), path ?? row.Scope, folder);
            shown = true;
        }
        if (shown) return;
        var scope = path ?? (read.Address.Kind == "file-acl" ? read.Address.Target : "Entire PC");
        if (read.Address.Kind is "windows-features" or "mitigations" && read.Value.ValueKind == System.Text.Json.JsonValueKind.Object && change.After.ValueKind == System.Text.Json.JsonValueKind.Object)
        {
            var fields = change.After.EnumerateObject().Where(property => property.Name != MitigationControl.SnapshotField && !(read.Value.TryGetProperty(property.Name, out var old) && ControlValues.Equal(property.Value, old))).Select(property => property.Name).ToArray();
            var owned = false;
            foreach (var row in rows)
            {
                var own = fields.Where(field => ControlsFor(row.Definition, read.Address, false).Any(control => control.Value.ValueKind == System.Text.Json.JsonValueKind.Object && control.Value.TryGetProperty(field, out _))).ToArray();
                if (own.Length == 0) continue;
                AddChange(row.Id, row.Name, Fields(own, read.Value), Fields(own, change.After), scope);
                owned = true;
            }
            static string Fields(string[] fields, System.Text.Json.JsonElement value) => string.Join("; ", fields.Select(field => field + ": " + (value.TryGetProperty(field, out var state) ? Humanize(state) : "Not set")));
            if (!owned) AddChange(null, read.Address.Kind == "mitigations" ? "Windows security mitigations" : "Windows features", Fields(fields, read.Value), Fields(fields, change.After), scope);
            return;
        }
        AddChange(rows.FirstOrDefault()?.Id, file ?? read.DisplayName ?? rows.FirstOrDefault()?.Name ?? read.Address.Target, DescribeControl(read.Address, read.Value), DescribeControl(read.Address, change.After), scope, folder);
    }
    private static IEnumerable<ControlAssignment> ControlsFor(TweakDefinition definition, ControlAddress address, bool claimed)
        => definition.Options.SelectMany(option => option.Controls ?? []).Where(control => Same(control.Address, address, claimed));
    private static bool Same(ControlAddress control, ControlAddress read, bool claimed) => control == read || claimed && Loose(control, read);
    private static bool Loose(ControlAddress control, ControlAddress read) =>
        string.Equals(control.Kind, read.Kind, StringComparison.OrdinalIgnoreCase) && string.Equals(control.Property, read.Property, StringComparison.OrdinalIgnoreCase);
    private static string? ControlChoice(WindowsTweakRow row, TweakControlRead read, System.Text.Json.JsonElement value, string[] chosen, bool claimed)
    {
        if (value.ValueKind == System.Text.Json.JsonValueKind.Null) return "Not set";
        claimed = claimed && row.Definition.Options.SelectMany(option => option.Controls ?? []).Where(control => Loose(control.Address, read.Address)).Select(control => control.Address.Target).Distinct(StringComparer.OrdinalIgnoreCase).Count() == 1;
        var matches = row.Definition.Options.Where(option =>
        {
            var controls = (option.Controls ?? []).Where(control => control.Address == read.Address).ToArray();
            if (controls.Length == 0) controls = (option.Controls ?? []).Where(control => Same(control.Address, read.Address, claimed)).ToArray();
            return controls.Length > 0 && controls.All(control => Matches(read, control, value));
        }).ToArray();
        var match = matches.FirstOrDefault(option => chosen.Contains(option.Id)) ?? matches.FirstOrDefault();
        return match is null ? null : Capitalize(row.Choices.First(choice => choice.Id == match.Id).Name);
    }
    private static bool Matches(TweakControlRead read, ControlAssignment control, System.Text.Json.JsonElement value)
    {
        try { return ControlComposition.Matches(new(read.Address.Target, "", read, read.Expand(control.Value, allowPending: true), control.Patch), value); }
        catch (Exception error) when (error is not OperationCanceledException) { return false; }
    }
    private static string ControlFallback(WindowsTweakRow row, TweakControlRead read, System.Text.Json.JsonElement value, bool claimed)
    {
        var patches = ControlsFor(row.Definition, read.Address, claimed).Where(control => control.Patch && control.Value.ValueKind == System.Text.Json.JsonValueKind.Object).ToArray();
        if (patches.Length == 0 || value.ValueKind != System.Text.Json.JsonValueKind.Object) return DescribeControl(read.Address, value);
        var field = patches[0].Value.EnumerateObject().First().Name;
        return value.TryGetProperty(field, out var state) ? Humanize(state) : "Not set";
    }
    private static string Capitalize(string text) => text.Length == 0 ? text : char.ToUpperInvariant(text[0]) + text[1..];
    private static string Humanize(System.Text.Json.JsonElement value) => value.ValueKind switch
    {
        System.Text.Json.JsonValueKind.String => value.GetString() switch { "ON" => "On", "OFF" => "Off", "NOTSET" => "Windows default", var text => text ?? "" },
        System.Text.Json.JsonValueKind.True => "On", System.Text.Json.JsonValueKind.False => "Off", System.Text.Json.JsonValueKind.Null => "Not set",
        _ => value.ToString(),
    };
    private static string DescribeControl(ControlAddress address, System.Text.Json.JsonElement value)
    {
        if (value.ValueKind == System.Text.Json.JsonValueKind.Null) return "Not set";
        if (value.ValueKind is System.Text.Json.JsonValueKind.True or System.Text.Json.JsonValueKind.False) return Switch(address.Property, value.GetBoolean());
        if (address.Kind == "service" && address.Property == "startup") return value.GetInt32() switch { 0 => "Boot", 1 => "System", 2 => "Automatic", 3 => "Manual", 4 => "Disabled", _ => value.ToString() };
        if (address.Kind == "defender" && address.Property == "SubmitSamplesConsent") return WindowsTweakRow.SampleSubmission(value.GetInt32()) ?? value.ToString();
        if (address.Kind == "hibernation") return value.GetProperty("mode").GetString() + " · Fast Startup " + (value.GetProperty("fastStartup").ValueKind == System.Text.Json.JsonValueKind.Null ? "not configured" : value.GetProperty("fastStartup").GetUInt32() == 0 ? "off" : "on");
        if (address.Kind == "hosts") return value.GetProperty("block").ValueKind == System.Text.Json.JsonValueKind.Null ? "No hosts block from this app" : "Reviewed hosts block present";
        if (address.Kind is "file-acl" or "file-ownership")
        {
            var acl = new RawAcl(Convert.FromBase64String(value.GetProperty("dacl").GetString()!), 0);
            var explicitRules = Enumerable.Range(0, acl.Count).Select(index => acl[index]).OfType<CommonAce>().Where(ace => (ace.AceFlags & AceFlags.Inherited) == 0)
                .Select(ace => (ace.AceQualifier == AceQualifier.AccessDenied ? "Deny " : "Allow ") + Account(ace.SecurityIdentifier.Value) + ": " + ((FileSystemRights)ace.AccessMask).ToString());
            return "Owner: " + Account(value.GetProperty("owner").GetString()!) + "\n" + string.Join("\n", explicitRules.DefaultIfEmpty("Permissions inherited from the parent folder"));
        }
        if (address.Kind == "power-plan") return "Active plan: " + value.GetProperty("active").GetString();
        if (value.ValueKind == System.Text.Json.JsonValueKind.Object && value.TryGetProperty("addresses", out var addresses)) return addresses.GetArrayLength() + " blocked addresses or ranges";
        if (address.Kind is "network-adapter" or "device-power" && value.ValueKind == System.Text.Json.JsonValueKind.Object)
            return string.Join(", ", value.EnumerateObject().GroupBy(device => device.Value.ValueKind is System.Text.Json.JsonValueKind.True or System.Text.Json.JsonValueKind.False ? Switch(address.Property, device.Value.GetBoolean())
                : device.Value.ValueKind == System.Text.Json.JsonValueKind.Object ? string.Join(", ", device.Value.EnumerateObject().Select(item => item.Name + " " + Humanize(item.Value))) : Humanize(device.Value))
                .Select(group => group.Key + " on " + group.Count() + (group.Count() == 1 ? " device" : " devices")));
        if (value.ValueKind == System.Text.Json.JsonValueKind.Object)
        {
            var text = string.Join("; ", value.EnumerateObject().Where(property => property.Name != MitigationControl.SnapshotField).Select(property => property.Name + ": " + Humanize(property.Value)));
            return text.Length > 300 ? text[..300] + "…" : text;
        }
        return Humanize(value);
    }
    private static string Switch(string property, bool value) => property switch
    {
        "running" => value ? "Running" : "Stopped",
        "blocked" => value ? "Blocked" : "Not blocked",
        _ when property.StartsWith("disable", StringComparison.OrdinalIgnoreCase) => value ? "Disabled" : "Enabled",
        _ => value ? "Enabled" : "Disabled",
    };
    private static string Account(string sid)
    {
        if (sid == OperationOwner.Current().UserSid) return "this Windows user";
        if (sid == "S-1-1-0") return "Everyone";
        if (sid == "S-1-5-18") return "SYSTEM";
        if (sid == "S-1-5-32-544") return "Administrators";
        return sid;
    }
    public void FilterPresets(string text)
    {
        Presets.Clear(); foreach (var preset in _presets.Where(preset => preset.Name.Contains(text ?? "", StringComparison.OrdinalIgnoreCase) &&
            (SelectedSection?.Id is null or "all" || _catalog!.Presets.Single(item => item.Id == preset.Id).Selections.All(selection => _all.Any(row => row.Id == selection.SettingId && row.SectionId == SelectedSection.Id)))).Take(50)) Presets.Add(preset);
    }
    public void FindSetting(string query) { CloseReview(); SelectedSection = AllSettings; Search = query; }
    private bool Listed(WindowsTweakRow row) => ShowAdvanced || IsPick(row) || !row.Definition.Advanced && !row.UnavailableHere;
    private void ShowSections()
    {
        var shown = Sections.Where(section => ShowAdvanced || _all.Count == 0 || section == AllSettings || _all.Any(row => row.SectionId == section.Id && Listed(row))).ToArray();
        if (shown.SequenceEqual(ShownSections)) return;
        if (SelectedSection is { } selected && !shown.Contains(selected)) SelectedSection = shown[0];
        for (var index = ShownSections.Count - 1; index >= 0; index--) if (!shown.Contains(ShownSections[index])) ShownSections.RemoveAt(index);
        for (var index = 0; index < shown.Length; index++) if (index == ShownSections.Count || ShownSections[index] != shown[index]) ShownSections.Insert(index, shown[index]);
    }
    private void Filter()
    {
        ShowSections();
        var searching = Searching;
        var search = WindowsTweakRow.RegistryPath(Search.Trim());
        var rows = _all.Where(row => (searching || SelectedSection?.Id is null or "all" || row.SectionId == SelectedSection.Id) && (_focusedSetting is null || row.Id == _focusedSetting) && Listed(row) && (searching || Category == "All groups" || row.Topic == Category) && (Source == "All sources" || row.Definition.Sources.Any(source => source.Product == Source)) &&
            (!searching || (row.Name + " " + row.Title + " " + row.Description + " " + row.Sources + (search.Contains('\\') ? " " + row.Location : "")).Contains(search, StringComparison.OrdinalIgnoreCase)))
            .OrderBy(row => row.IsNetwork ? row.Topic switch { "Connection" => 0, "Adapter" => 1, "Local network" => 2, "Wireless" => 3, "Firewall" => 4, "DNS" => 5, _ => 6 } : 0).ThenBy(row => ShowAdvanced ? row.Name : row.Title, StringComparer.OrdinalIgnoreCase).ToArray();
        if (!rows.SequenceEqual(Rows)) Rows = new(rows);
        OnPropertyChanged(nameof(HasRows)); OnPropertyChanged(nameof(ShowEmpty)); OnPropertyChanged(nameof(Searching)); OnPropertyChanged(nameof(SectionTitle)); OnPropertyChanged(nameof(SearchHint));
    }
    public async Task ReviewOwnershipAsync(string path)
    {
        if (!CanEdit) return;
        Busy = true; Invalidate();
        var before = DataGeneration.Snapshot();
        var own = DataGeneration.BeginOwn();
        try
        {
            var review = await App.Operations.PreviewOwnershipAsync(path);
            _catalog = (await App.Operations.ReadWindowsTweakCatalogAsync(true)).Catalog;
            ProfileId = review.Plan.ProfileId; _review = review;
            AcceptOwn(before, own);
            AddNativeChanges(review.Plan.Controls?.Changes ?? [], review.Plan.Profiles);
            Status = "Review file ownership"; Detail = path + "\nChanges this item's permissions only. File contents and child items are not changed.";
        }
        catch (Exception error) { Status = "Couldn't review file ownership. Check the path and try again."; Detail = error.Message; }
        finally { DataGeneration.EndOwn(); Busy = false; ResumeQuietRead(); }
    }
    private void ResumeQuietRead()
    {
        if (_quietRevision is not null && DataGeneration.IsCurrent(_loadedGeneration)) _refresh = RefreshQuietlyAsync(_refresh);
    }
    private void AcceptOwn(long before, DataGeneration.OwnChanges own)
    {
        if (_loadedGeneration >= 0 && _loadedGeneration == before && StaleNotice.Length == 0 && DataGeneration.OwnAccepted(before, own)) _loadedGeneration = before + own.Bumps;
    }
    public async Task OwnAsync(Func<Task> operation)
    {
        var before = DataGeneration.Snapshot();
        var own = DataGeneration.BeginOwn();
        try { await operation(); AcceptOwn(before, own); }
        finally { DataGeneration.EndOwn(); ResumeQuietRead(); }
    }
    private void Invalidate() { _revision++; _reviewingRecovery = false; _review = null; _reviewedChoices = null; _restoringChoices = false; _deferredDetail = ""; Approved = false; AcceptedDataLoss = false; Changes.Clear(); Notify(); }
    private void Notify()
    {
        UpdateSections();
        foreach (var name in new[] { nameof(HasValueChanges), nameof(HasFpsPreset), nameof(ShowFpsPreset), nameof(CanShowFpsPreset), nameof(FpsPresetLabel), nameof(SecurityWarning), nameof(SearchHint), nameof(CanPickReview), nameof(CanClear), nameof(ShowEmpty), nameof(CanRefresh), nameof(CanEdit), nameof(CanReviewRecovery), nameof(CanApproveReview), nameof(ShowProfileName), nameof(CanReview), nameof(CanApply), nameof(CanRestore), nameof(HasReview), nameof(HasDataLoss), nameof(DataLossText), nameof(ApplyLabel), nameof(SelectionText) }) OnPropertyChanged(name);
    }

    private void SetLoadedStatus(TweakInspection inspection)
    {
        if (_recovery?.Pending is { } pending)
        {
            Status = pending.Phase == "awaiting-restart"
                ? "Restart needed to finish undoing Windows changes"
                : "An earlier Windows change didn't finish";
            Detail = pending.Phase == "awaiting-restart"
                ? "Restart Windows (use Restart, not Shut down), then select Refresh and Review recovery before making more changes."
                : "An earlier Windows change was interrupted. Select Review recovery before making more changes.";
            return;
        }
        Status = SelectionText;
        Detail = string.Join("\n", inspection.State?.Notices ?? []);
    }
}
