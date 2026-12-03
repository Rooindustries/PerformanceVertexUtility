#nullable enable
using System.Text.Json;

namespace RooIndustries.Optimizer;

public static class TweakReceipts
{
    public const int InlineBytes = 1024;
    private const string Incomplete =
        "The saved tweak state is incomplete or belongs to another Windows user, machine, or store.";

    public static byte[] Store(TweakState state, Dictionary<string, byte[]> values)
    {
        state.History = state.History
            .Select(entry => entry with { Changes = Changes(entry.Changes, Out(null)) }).ToArray();
        state.CreatedKeys = Distinct(state.CreatedKeys);
        return TweakEngine.Fit(state, item =>
        {
            values.Clear();
            return Serialize(item, values);
        });
    }

    public static TweakState Read(byte[] bytes, Func<string, byte[]?> stored)
    {
        var state = OperationFiles.Deserialize<TweakState>(bytes);
        RegistryValueData? In(RegistryValueData? value)
        {
            if (value?.Sha256 is not { } hash) return value;
            var data = stored(hash);
            if (data is null || value.Bytes.Length != 0 || OperationFiles.Hash(data) != hash)
                throw new InvalidDataException(Incomplete);
            return value with { Bytes = data, Sha256 = null };
        }
        var keys = state.CreatedKeys is null ? null! : Distinct(state.CreatedKeys);
        return state with { Profiles = Profiles(Join(state.Profiles), In), Held = Held(state.Held, In), CreatedKeys = keys };
    }

    public static TweakState? Settled(Func<RegistryValueData?> state, Func<RegistryValueData?, TweakState?> decode)
    {
        while (true)
        {
            var saved = state();
            try { return decode(saved); }
            catch (InvalidDataException) when (!TweakRead.SameValue(saved, state())) { }
        }
    }

    public static byte[] Journal(ControlJournal journal)
    {
        var profiles = journal.Plan.Profiles.Select(profile => profile with { Claims = [] }).ToArray();
        var plan = journal.Plan with { Expected = [], Changes = [], Held = [], Profiles = profiles };
        return JsonSerializer.SerializeToUtf8Bytes(journal with { Plan = plan }, OperationFiles.Json);
    }

    public static long UndoBytes(TweakState state)
    {
        var zero = new string('0', 64);
        var claims = state.Profiles.SelectMany(profile => profile.Claims).ToLookup(claim => claim.Target.Id);
        var keys = new Dictionary<string, TweakCreatedKey>(StringComparer.OrdinalIgnoreCase);
        RegistryValueData Most(RegistryAddress address) => new(address.ValueName!, 11, new byte[InlineBytes]);
        TweakMutation Worst(TweakHeldValue held)
        {
            var address = claims[held.Original.Id].Select(claim => claim.Target.Address).Append(held.Original.Address)
                .MaxBy(item => JsonSerializer.SerializeToUtf8Bytes(item, OperationFiles.Json).Length)!;
            var parts = held.Original.NativeKey.Split('\\');
            var natives = Enumerable.Range(4, Math.Max(0, parts.Length - 3))
                .Select(count => string.Join('\\', parts.Take(count))).ToArray();
            var paths = natives.Select(native => string.Join('\\', native.Split('\\').Skip(3))).ToArray();
            for (var index = 0; index < natives.Length; index++)
            {
                var key = address with
                {
                    Hive = "LocalMachine", KeyPath = paths[index], Kind = "key", ValueName = null,
                };
                keys.TryAdd(natives[index], new(key, natives[index], zero));
            }
            var before = held.Original with
            {
                Address = address, KeyExists = false, Value = Most(address), MissingKeys = paths,
            };
            return new(before, Most(address));
        }
        var changes = state.Held.Select(Worst).ToArray();
        var profile = state.Profiles.Select(item => item.Id).Append("").MaxBy(id => id.Length)!;
        var controls = state.Controls?.Select(held => new ControlMutation(held.Original, held.Applied)).ToArray();
        var latest = DateTime.SpecifyKind(DateTime.MaxValue, DateTimeKind.Utc);
        var entry = new TweakHistory(zero[..32], zero, profile, latest, changes, controls);
        var worst = state.Held.Select(held => held with
        {
            Applied = Most(held.Original.Address), RestoreValue = Most(held.Original.Address), Composed = false,
        }).ToArray();
        var notices = new[] { RegistryTweakStore.RestartNotice };
        TweakCreatedKey[] created = [.. Distinct(state.CreatedKeys), .. keys.Values];
        var undone = state with { Held = worst, CreatedKeys = created, History = [entry], Notices = notices };
        return Serialize(undone, null).LongLength;
    }

    private static TweakCreatedKey[] Distinct(TweakCreatedKey[] keys) =>
        keys.GroupBy(key => key.NativeKey, StringComparer.OrdinalIgnoreCase).Select(group => group.Last()).ToArray();
    private static Func<RegistryValueData?, RegistryValueData?> Out(Dictionary<string, byte[]>? values) => value =>
    {
        if (value is null || value.Bytes.Length <= InlineBytes) return value;
        var hash = OperationFiles.Hash(value.Bytes);
        values?.TryAdd(hash, value.Bytes);
        return value with { Bytes = [], Sha256 = hash };
    };
    private static byte[] Serialize(TweakState state, Dictionary<string, byte[]>? values)
    {
        var saved = state with
        {
            Profiles = Profiles(Split(state.Profiles), Out(values)), Held = Held(state.Held, Out(values)),
        };
        return JsonSerializer.SerializeToUtf8Bytes(saved, OperationFiles.Json);
    }
    private const string Audio = "~audio";
    private static bool Sound(ControlClaim claim) => claim.Target.Address.Kind == "audio-endpoint";
    private static TweakProfile[] Split(TweakProfile[] profiles) => profiles?.SelectMany(profile =>
    {
        var sound = (profile?.Controls ?? []).Where(Sound).ToArray();
        if (sound.Length == 0 || profile!.Claims.Length == 0 && sound.Length == profile.Controls!.Length) return new[] { profile! };
        var settings = sound.Select(claim => claim.SettingId).ToHashSet(StringComparer.Ordinal);
        return
        [
            profile with { Selections = profile.Selections.Where(item => !settings.Contains(item.SettingId)).ToArray(), Controls = profile.Controls!.Where(claim => !Sound(claim)).ToArray() },
            new TweakProfile(profile.Id + Audio, profile.CatalogHash, profile.Selections.Where(item => settings.Contains(item.SettingId)).ToArray(), [], sound),
        ];
    }).ToArray()!;
    private static TweakProfile[] Join(TweakProfile[] profiles)
    {
        if (profiles is null) return profiles!;
        bool Companion(TweakProfile? item) => item is { Claims.Length: 0, Controls: { Length: > 0 } controls } && item.Id.EndsWith(Audio, StringComparison.Ordinal) &&
            controls.All(Sound) && profiles.Any(other => other is not null && other.Id + Audio == item.Id);
        return profiles.Where(profile => !Companion(profile)).Select(profile => profiles.FirstOrDefault(item => Companion(item) && item!.Id == profile?.Id + Audio) is { } sound ? profile with
        {
            Selections = profile.Selections.Concat(sound.Selections).OrderBy(item => item.SettingId, StringComparer.Ordinal).ThenBy(item => item.OptionId, StringComparer.Ordinal).ToArray(),
            Controls = (profile.Controls ?? []).Concat(sound.Controls!).OrderBy(claim => claim.SettingId, StringComparer.Ordinal).ToArray(),
        } : profile).ToArray();
    }
    private static TweakRead Value(TweakRead read, Func<RegistryValueData?, RegistryValueData?> map) =>
        read with { Value = map(read.Value) };
    private static TweakMutation[] Changes(TweakMutation[] changes, Func<RegistryValueData?, RegistryValueData?> map) =>
        changes.Select(change => new TweakMutation(Value(change.Before, map), map(change.After))).ToArray();
    private static TweakHeldValue[] Held(TweakHeldValue[] held, Func<RegistryValueData?, RegistryValueData?> map) =>
        held?.Select(item => item with
        {
            Original = Value(item.Original, map),
            Applied = map(item.Applied),
            RestoreValue = map(item.RestoreValue),
        }).ToArray()!;
    private static TweakProfile[] Profiles(TweakProfile[] profiles, Func<RegistryValueData?, RegistryValueData?> map) =>
        profiles?.Select(profile => profile is null ? profile! : profile with
        {
            Claims = profile.Claims?.Select(claim => claim with
            {
                Target = Value(claim.Target, map), Desired = map(claim.Desired),
            }).ToArray()!,
        }).ToArray()!;
}
