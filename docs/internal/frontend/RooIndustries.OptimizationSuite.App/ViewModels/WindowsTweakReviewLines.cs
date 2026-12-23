#nullable enable
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using RooIndustries.Optimizer;

namespace RooIndustries.OptimizationSuite.ViewModels;

public sealed record WindowsChangeRow(string? SettingId, string Name, string Before, string After, string Target)
{
    public override string ToString() => Name + ": " + Before + " → " + After;
}

public partial class WindowsTweaksViewModel
{
    private void AddChange(string? settingId, string name, string before, string after, string target)
    {
        if (!ShowAdvanced) { before = WindowsTweakPresentation.PlainChoice(before); after = WindowsTweakPresentation.PlainChoice(after); }
        var index = settingId is null ? -1 : Changes.Select(change => change.SettingId).ToList().IndexOf(settingId);
        if (index < 0) { Changes.Add(new(settingId, name, before, after, target)); return; }
        static string Both(string first, string second) => first.Split(", ").Contains(second) ? first : first + ", " + second;
        Changes[index] = Changes[index] with { Before = Both(Changes[index].Before, before), After = Both(Changes[index].After, after) };
    }

    private void AddValueChange(TweakMutation change, IEnumerable<TweakProfile> profiles)
    {
        var read = change.Before;
        var claims = profiles.SelectMany(profile => profile.Claims).Where(claim => claim.Target.Id == read.Id).ToArray();
        var shown = false;
        foreach (var setting in claims.GroupBy(claim => claim.SettingId))
        {
            if (_all.FirstOrDefault(row => row.Id == setting.Key) is not { } row) continue;
            var before = DescribeSetting(row.Definition, setting, read, read.Value);
            var after = DescribeSetting(row.Definition, setting, read, change.After);
            if (before == after && setting.All(claim => claim.Token is not null || claim.Bits is not null)) continue;
            AddChange(row.Id, row.Name, before, after, row.Scope);
            shown = true;
        }
        if (shown) return;
        var id = claims.FirstOrDefault()?.SettingId;
        AddChange(id, SettingName(id), Describe(read.Value), Describe(change.After), read.Address.Hive == "CurrentUser" ? "This user" : "Entire PC");
    }

    private string SettingName(string? id) => _all.FirstOrDefault(row => row.Id == id)?.Name ?? (id == "restore-point-frequency" ? WindowsTweakPresentation.RestorePointLimit : "Windows setting");

    private static string DescribeSetting(TweakDefinition definition, IEnumerable<TweakClaim> claims, TweakRead read, RegistryValueData? value)
    {
        if (value is null) return "Not set";
        var field = claims.First();
        try
        {
            var part = field.Token is { } token ? TweakTokens.Get(value, token.Name) : null;
            if (field.Token is not null && part is null) return "Not set";
            var chosen = claims.FirstOrDefault(claim => TweakComposition.Matches(claim, value))?.OptionId;
            var option = definition.Options.FirstOrDefault(option => option.Id == chosen) ?? definition.Options.FirstOrDefault(option => option.SameAs is null && option.Changes.Any(assignment =>
                string.Equals(assignment.Address.ValueName, read.Address.ValueName, StringComparison.OrdinalIgnoreCase)
                && TweakComposition.Matches(field with { Desired = TweakEngine.Desired(assignment), Token = assignment.Token, Bits = assignment.Bits }, value)));
            if (option is not null) return WindowsTweakRow.DisplayChoice(WindowsTweakPresentation.Choice(definition, option));
            if (part is not null) return part;
        }
        catch (InvalidDataException) { return "Custom value"; }
        return field.Bits is not null ? "Custom value" : WindowsTweakPresentation.For(definition).Section == "network" ? "Custom preference" : Describe(value);
    }

    private static string Describe(RegistryValueData? value) => value is null ? "Not set" : value.Type == 4 ? BitConverter.ToUInt32(value.Bytes).ToString()
        : value.Type is 1 or 2 ? System.Text.Encoding.Unicode.GetString(value.Bytes).TrimEnd('\0') : "Type " + value.Type + " · " + value.Bytes.Length + " bytes";
}
