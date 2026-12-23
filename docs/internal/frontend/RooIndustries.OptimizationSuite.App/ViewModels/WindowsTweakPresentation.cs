using System;
using System.Collections.Generic;
using System.IO;
using System.Text.Json;
using CommunityToolkit.Mvvm.ComponentModel;
using RooIndustries.Optimizer;

namespace RooIndustries.OptimizationSuite.ViewModels;

public partial class TweakSection : ObservableObject
{
    public string Id { get; }
    public string Name { get; }
    public string Icon => "tweak-" + Id;
    [ObservableProperty] private bool _isSelected;
    [ObservableProperty]
    [NotifyPropertyChangedFor(nameof(Selection))]
    [NotifyPropertyChangedFor(nameof(SelectionAccessibleName))]
    private int _selectedCount;
    public string Selection => SelectedCount == 0 ? "" : SelectedCount.ToString();
    public string SelectionAccessibleName => SelectedCount + " picked";
    public TweakSection(string id, string name) { Id = id; Name = name; }
    public override string ToString() => Name;
}

public sealed record TweakPresentation(string Section, string? Name = null, string? Description = null, string? Topic = null, Dictionary<string, string>? Choices = null, string? Summary = null, Dictionary<string, JsonElement>? Defaults = null);

public static class WindowsTweakPresentation
{
    private static readonly Lazy<Dictionary<string, TweakPresentation>> Entries = new(() =>
    {
        using var stream = typeof(WindowsTweakPresentation).Assembly.GetManifestResourceStream("RooIndustries.TweakPresentation.json") ?? throw new FileNotFoundException("The setting descriptions are missing.");
        return JsonSerializer.Deserialize<Dictionary<string, TweakPresentation>>(stream, OperationFiles.Json) ?? throw new InvalidDataException("The setting descriptions are incomplete.");
    });
    private static readonly Lazy<Dictionary<string, string>> Icons = new(() =>
    {
        using var stream = typeof(WindowsTweakPresentation).Assembly.GetManifestResourceStream("RooIndustries.TweakIcons.json") ?? throw new FileNotFoundException("The setting icons are missing.");
        return JsonSerializer.Deserialize<Dictionary<string, string>>(stream) ?? throw new InvalidDataException("The setting icons are incomplete.");
    });
    public static string Icon(TweakDefinition definition) => Icons.Value.TryGetValue(definition.Id, out var asset)
        ? "ms-appx:///Assets/Icons/Settings/" + asset
        : "ms-appx:///Assets/Icons/tweak-" + For(definition).Section + ".svg";
    public static TweakSection[] Sections() =>
    [
        new("gaming", "Gaming"),
        new("network", "Network"),
        new("debloat", "Debloat"),
        new("apps", "Apps"),
        new("privacy", "Privacy"),
        new("windows", "Windows"),
        new("updates", "Updates"),
        new("devices", "Devices"),
        new("security", "Security"),
        new("services", "Services"),
        new("all", "All settings"),
    ];
    public static TweakPresentation For(TweakDefinition definition) => Entries.Value.GetValueOrDefault(definition.Id) ?? new(definition.Category switch
    {
        "Network" => "network", "Privacy" => "privacy", "Security" => "security", "Services" or "Scheduled tasks" => "services",
        "Gaming and display" => "gaming", "Devices" => "devices", "Windows Update" => "updates", "Apps and browsers" => "apps", _ => "windows",
    });
    public static string Choice(TweakDefinition definition, TweakOption option) => For(definition).Choices?.GetValueOrDefault(option.Id) ?? option.Name;
}
