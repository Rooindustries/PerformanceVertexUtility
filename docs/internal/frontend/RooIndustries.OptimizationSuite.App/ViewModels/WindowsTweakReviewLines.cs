#nullable enable
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading.Tasks;
using RooIndustries.OptimizationSuite.Services;
using RooIndustries.Optimizer;

namespace RooIndustries.OptimizationSuite.ViewModels;

public sealed record WindowsChangeRow(string? SettingId, string Name, string[] Old, string[] New, string Target, string? Folder = null, bool SavedOnly = false)
{
    public string Before => string.Join(", ", Old.Distinct());
    public string After => string.Join(", ", New.Distinct());
    public string Place => Folder ?? Target;
    public string? Path => Folder is null ? null : Target;
    public override string ToString() => Name + (Path is null ? "" : ", " + Path) + ": " + Before + " → " + After;
}

public partial class WindowsTweaksViewModel
{
    private void AddChange(string? settingId, string name, string before, string after, string target, string? folder = null)
    {
        if (!ShowAdvanced) { before = WindowsTweakPresentation.PlainChoice(before); after = WindowsTweakPresentation.PlainChoice(after); }
        var index = settingId is null ? -1 : Changes.Select(change => change.SettingId).ToList().IndexOf(settingId);
        if (index < 0) { Changes.Add(new(settingId, name, [before], [after], target, folder)); return; }
        Changes[index] = Changes[index] with { Old = [.. Changes[index].Old, before], New = [.. Changes[index].New, after] };
    }

    private bool ChangesWindows => Changes.Any(change => !change.SavedOnly);
    private string ReviewCount => Changes.Count == 1 ? "1 change ready to review" : Changes.Count + " changes ready to review";

    private void AddResaved(WindowsTweakRow[] resaved, Func<WindowsTweakRow, string> before)
    {
        foreach (var row in resaved.Where(row => Changes.All(change => change.SettingId != row.Id)))
            if (row.Choices.FirstOrDefault(choice => choice.Id == row.ChoiceId(before(row))) is { Id.Length: > 0 } saved && saved != row.Selected)
                Changes.Add(new(row.Id, row.Name, [Shown(saved)], [row.Selected.Id.Length == 0 ? "Removed" : Shown(row.Selected)], row.Scope, SavedOnly: true));
        string Shown(TweakChoice choice) => ShowAdvanced ? choice.Name : WindowsTweakPresentation.PlainChoice(choice.Name);
    }

    private static bool Spares(TweakState state, TweakPlan plan, WindowsTweakRow[] dropped)
    {
        bool Dropped(string profile, string setting) => profile == plan.ProfileId && dropped.Any(row => row.Id == setting);
        var claims = state.Profiles.SelectMany(profile => profile.Claims.Select(claim => (claim.Target.Id, claim.SettingId))
            .Concat((profile.Controls ?? []).Select(claim => (claim.Target.Id, claim.SettingId)))
            .Select(claim => (claim.Id, Dropped: Dropped(profile.Id, claim.SettingId)))).ToLookup(claim => claim.Dropped, claim => claim.Id);
        var free = claims[true].Except(claims[false]).ToHashSet(StringComparer.Ordinal);
        HashSet<string> Rest(TweakProfile[] profiles, TweakHeldValue[] values, ControlHeld[]? controls) =>
        [
            .. profiles.SelectMany(profile => profile.Selections.Where(item => !Dropped(profile.Id, item.SettingId)).Select(item => profile.Id + ": " + item)),
            .. values.Where(item => !free.Contains(item.Original.Id)).Select(item => JsonSerializer.Serialize(item, OperationFiles.Json)),
            .. (controls ?? []).Where(item => !free.Contains(item.Original.Id)).Select(item => JsonSerializer.Serialize(item, OperationFiles.Json)),
        ];
        return plan.BeforeRevision == state.Revision && Rest(state.Profiles, state.Held, state.Controls).SetEquals(Rest(plan.Profiles, plan.Held, plan.Controls?.Held))
            && plan.Changes.Select(change => change.Before.Id).Concat((plan.Controls?.Changes ?? []).Select(change => change.Before.Id)).All(free.Contains);
    }

    private static string StaysNote(TweakState state, TweakPlan plan, WindowsTweakRow[] dropped)
    {
        var own = state.Profiles.Single(profile => profile.Id == plan.ProfileId);
        var set = own.Claims.Where(claim => plan.Changes.Any(change => change.Before.Id == claim.Target.Id && TweakComposition.Matches(claim, change.Before.Value) && !TweakComposition.Matches(claim, change.After))).Select(claim => claim.SettingId)
            .Concat((own.Controls ?? []).Where(claim => (plan.Controls?.Changes ?? []).Any(change => change.Before.Id == claim.Target.Id && ControlComposition.Matches(claim, change.Before.Value) && !ControlComposition.Matches(claim, change.After))).Select(claim => claim.SettingId)).ToHashSet();
        return string.Join("\n", dropped.Where(row => set.Contains(row.Id)).Select(row => row.Name + " stays as it is in Windows, because turning it back could change another setting. Undo can still turn it back."));
    }

    private void AddValueChanges(IEnumerable<TweakMutation> changes, TweakProfile[] profiles)
    {
        foreach (var change in changes.OrderBy(change => change.Before.Address.KeyPath, StringComparer.OrdinalIgnoreCase).ThenBy(change => change.Before.Address.ValueName, StringComparer.OrdinalIgnoreCase)
            .ThenBy(change => change.Before.Address.Hive, StringComparer.Ordinal).ThenBy(change => change.Before.Address.View, StringComparer.Ordinal)) AddValueChange(change, profiles);
    }

    private void AddNativeChanges(IEnumerable<ControlMutation> changes, TweakProfile[] profiles)
    {
        foreach (var change in changes.OrderBy(change => change.Before.Address.Key, StringComparer.Ordinal)) AddNativeChange(change, profiles);
    }

    private void AddValueChange(TweakMutation change, IEnumerable<TweakProfile> profiles)
    {
        var read = change.Before;
        var claims = profiles.SelectMany(profile => profile.Claims).Where(claim => claim.Target.Id == read.Id).ToArray();
        bool Here(TweakAssignment assignment) => assignment.Address.Hive == read.Address.Hive
            && string.Equals(assignment.Address.KeyPath, read.Address.KeyPath, StringComparison.OrdinalIgnoreCase)
            && string.Equals(assignment.Address.ValueName, read.Address.ValueName, StringComparison.OrdinalIgnoreCase);
        var shown = false;
        foreach (var row in WithCovered(RowsOf(claims.Select(claim => claim.SettingId)), option => option.Changes, Here))
        {
            var own = claims.Where(claim => claim.SettingId == row.Id).ToArray();
            var before = DescribeSetting(row.Definition, claims[0], own, read, read.Value);
            var after = DescribeSetting(row.Definition, claims[0], own, read, change.After);
            var whole = (own.FirstOrDefault() ?? claims[0]) is { Token: null, Bits: null };
            if (whole && before == after && read.Value?.Type != change.After?.Type)
            {
                before = Describe(read.Value, change.After);
                after = Describe(change.After, read.Value);
            }
            if (before == after && own.All(claim => claim.Token is not null || claim.Bits is not null)) continue;
            AddChange(row.Id, row.Name, before, after, row.Scope);
            shown = true;
        }
        if (shown || (claims.Length > 0 && claims.All(claim => claim.Token is not null) && Parts(read.Value).SequenceEqual(Parts(change.After)))) return;
        var id = claims.FirstOrDefault()?.SettingId;
        AddChange(id, SettingName(id), Describe(read.Value, change.After), Describe(change.After, read.Value), read.Address.Hive == "CurrentUser" ? "This user" : "Entire PC");
    }

    private WindowsTweakRow[] RowsOf(IEnumerable<string> ids) => ids.Distinct().Select(id => _all.FirstOrDefault(row => row.Id == id)).OfType<WindowsTweakRow>().ToArray();

    private string[]? ChangedIds()
    {
        if (!ShowProfileName || _inspection is not { } loaded) return null;
        var controls = _review?.Plan.Controls;
        if (controls is not null && (controls.Changes.Any(change => TweakEngine.ReadsFeatures(change.Before.Address))
            || controls.Expected.Any(read => TweakEngine.ReadsFeatures(read.Address) && !loaded.Settings.Any(status => status.Controls?.Any(seen => seen.Same(read)) == true)))) return null;
        var changed = (_review?.Plan.Expected ?? []).Select(read => read.Id).Concat((controls?.Expected ?? []).Select(read => read.Id)).ToHashSet(StringComparer.Ordinal);
        var profiles = (loaded.State?.Profiles ?? []).Concat(_review?.Plan.Profiles ?? []).ToArray();
        var ids = profiles.Where(profile => profile.Id == ProfileId.Trim()).SelectMany(profile => profile.Selections).Concat(_reviewedChoices ?? []).Select(selection => selection.SettingId)
            .Concat(_all.Where(row => row.Saved.Id.Length > 0).Select(row => row.Id))
            .Concat(profiles.SelectMany(profile => profile.Claims).Where(claim => changed.Contains(claim.Target.Id)).Select(claim => claim.SettingId))
            .Concat(profiles.SelectMany(profile => profile.Controls ?? []).Where(claim => changed.Contains(claim.Target.Id)).Select(claim => claim.SettingId))
            .Concat(loaded.Settings.Where(status => status.Observations.Any(read => changed.Contains(read.Id)) || status.Controls?.Any(read => changed.Contains(read.Id)) == true).Select(status => status.Id))
            .Distinct().ToArray();
        var rows = RowsOf(ids);
        if (rows.Length != ids.Length) return null;
        return rows.Where(row => !row.Definition.Options.Any(option => (option.Controls ?? []).Any(control => TweakEngine.ReadsFeatures(control.Address)))).Select(row => row.Id).ToArray();
    }

    private async Task<bool> TryRefreshChangedAsync(string[]? ids)
    {
        if (ids is null || _inspection is not { } loaded || !DataGeneration.IsCurrent(_loadedGeneration)) return false;
        try
        {
            var recoveryRead = App.Operations.ReadWindowsRecoveryAsync(true);
            var changedRead = App.Operations.ReadChangedWindowsTweaksAsync(ids);
            await Task.WhenAll(recoveryRead, changedRead);
            var recovery = await recoveryRead;
            var inspection = await changedRead;
            if (recovery.Pending is not null || TweakEngine.HasTransientErrors(inspection) || !inspection.Settings.Select(status => status.Id).Order().SequenceEqual(ids.Order()) || !DataGeneration.IsCurrent(_loadedGeneration)) return false;
            var statuses = loaded.Settings.ToDictionary(status => status.Id, StringComparer.Ordinal);
            foreach (var status in inspection.Settings) statuses[status.Id] = status;
            _loading = true; _loadVersion++;
            StaleNotice = ""; _userPicked = false; _userRows.Clear(); SelectedPreset = null;
            foreach (var row in _all) row.Reset();
            ShowStatuses(recovery, inspection with { Settings = [.. statuses.Values] }, statuses, _loadedGeneration);
            return true;
        }
        catch (Exception error) { AppLog.Write("windows-settings", "Reading the changed settings failed: " + error.Message); return false; }
        finally { _loading = false; }
    }

    private async Task RefreshQuietlyAsync(Task? running)
    {
        var version = _loadVersion;
        if (running is not null) await running;
        if (version == _loadVersion && _quietRevision is not null && DataGeneration.IsCurrent(_loadedGeneration)) await RefreshStatusAsync(quiet: true);
    }

    private WindowsTweakRow[] WithCovered<T>(WindowsTweakRow[] rows, Func<TweakOption, IEnumerable<T>> writes, Func<T, bool> here)
    {
        if (!rows.Any(row => row.Definition.Options.Any(option => writes(option).Count() > 1))) return rows;
        return [.. rows, .. _all.Where(row => !rows.Contains(row) && row.Definition.Options.All(option => writes(option).Any() && writes(option).All(here)))];
    }

    private string SettingName(string? id) => _all.FirstOrDefault(row => row.Id == id)?.Name ?? (id == "restore-point-frequency" ? WindowsTweakPresentation.RestorePointLimit : "Windows setting");

    private static string DescribeSetting(TweakDefinition definition, TweakClaim any, TweakClaim[] claims, TweakRead read, RegistryValueData? value)
    {
        if (value is null) return "Not set";
        var field = claims.FirstOrDefault() ?? any;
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
        return field.Bits is not null ? "Custom value" : Describe(value);
    }

    private static string Describe(RegistryValueData? value, RegistryValueData? other)
    {
        var text = Describe(value);
        return value?.Type is 1 or 2 && other is not null && other.Type != value.Type && Describe(other) == text ? (value.Type == 2 ? "Expandable text \"" : "Text \"") + text + "\"" : text;
    }

    private static IEnumerable<string> Parts(RegistryValueData? value) => Describe(value).Split(';', StringSplitOptions.RemoveEmptyEntries).Order(StringComparer.Ordinal);

    private static string Describe(RegistryValueData? value) => value is null ? "Not set" : value.Type == 4 ? BitConverter.ToUInt32(value.Bytes).ToString()
        : value.Type is 1 or 2 ? System.Text.Encoding.Unicode.GetString(value.Bytes).TrimEnd('\0') : "Bytes " + BitConverter.ToString(value.Bytes).Replace('-', ' ');
}
