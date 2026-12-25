using System.Collections.Generic;
using System.Text.Json.Serialization;

namespace RooIndustries.OptimizationSuite.Models;

public sealed class NvidiaNipProfile
{
    [JsonPropertyName("profileId")] public string? ProfileId { get; set; }
    [JsonPropertyName("name")] public string? Name { get; set; }
    [JsonPropertyName("profileNameInNip")] public string? ProfileNameInNip { get; set; }
    [JsonPropertyName("sourceFile")] public string? SourceFile { get; set; }
    [JsonPropertyName("settingCount")] public int SettingCount { get; set; }
    [JsonPropertyName("supportedHardware")] public List<string>? SupportedHardware { get; set; }
    [JsonPropertyName("risk")] public string? Risk { get; set; }
}
