#nullable enable
using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace RooIndustries.Optimizer;

public static class TweakReceipts
{
    public const int InlineBytes = 1024;
    public const string Audio = "Audio";
    public const string PendingAudio = "PendingAudio";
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
        state = state with { Profiles = Profiles(state.Profiles, In), Held = Held(state.Held, In), CreatedKeys = keys };
        if (stored(Audio) is not { } sound || state.Profiles is null) return state;
        return Join(state, OperationFiles.Deserialize<SavedAudio>(sound));
    }

    public static TweakState? Settled(Func<RegistryValueData?> state, Func<RegistryValueData?, TweakState?> decode)
    {
        for (var attempt = 0; attempt < 100; attempt++)
        {
            var saved = state();
            try
            {
                var read = decode(saved);
                if (TweakRead.SameValue(saved, state())) return read;
            }
            catch (InvalidDataException) when (!TweakRead.SameValue(saved, state())) { }
        }
        throw new IOException(RegistryTweakStore.Busy);
    }

    public static byte[] Journal(ControlJournal journal, Dictionary<string, byte[]> values, string? after)
    {
        var profiles = journal.Plan.Profiles.Select(profile => profile with { Claims = [] }).ToArray();
        var plan = journal.Plan with { Expected = [], Changes = [], Held = [], Profiles = profiles };
        journal = journal with { Plan = plan };
        values.Clear();
        if (journal.Plan.Controls?.Changes.Any(change => Sound(change.Before)) != true)
            return JsonSerializer.SerializeToUtf8Bytes(journal, OperationFiles.Json);
        var held = new SavedJournal(after, journal);
        values[PendingAudio] = JsonSerializer.SerializeToUtf8Bytes(held, OperationFiles.Json);
        return JsonSerializer.SerializeToUtf8Bytes(Part(journal, false), OperationFiles.Json);
    }

    public static ControlJournal? Pending(byte[]? saved, byte[]? sound, TweakState? state)
    {
        var journal = saved is null ? null : OperationFiles.Deserialize<ControlJournal>(saved);
        if (sound is null) return journal;
        var held = OperationFiles.Deserialize<SavedJournal>(sound);
        if (journal is not null && journal.Plan.OperationId != held.Journal.Plan.OperationId) return journal;
        return Owner(journal is null ? Part(held.Journal, true) : held.Journal, held.After, state);
    }

    public static string Operation(string name, byte[] bytes) => (name == PendingAudio
        ? OperationFiles.Deserialize<SavedJournal>(bytes).Journal
        : OperationFiles.Deserialize<ControlJournal>(bytes)).Plan.OperationId;

    public static ControlJournal Owner(ControlJournal journal, string? after, TweakState? state)
    {
        var plan = journal.Plan;
        if (state?.Profiles?.Any(profile => profile?.Id == plan.ProfileId) != true) return journal;
        if (Touched(state, plan.BeforeRevision, after)?.Contains(plan.ProfileId) == false) return journal;
        var id = Free(plan.ProfileId, [.. state.Profiles], plan.Profiles);
        var profiles = plan.Profiles
            .Select(profile => profile.Id == plan.ProfileId ? profile with { Id = id } : profile).ToArray();
        return journal with { Plan = plan with { ProfileId = id, Profiles = profiles } };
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
        if (Split(state) is { } split)
        {
            values?.TryAdd(Audio, JsonSerializer.SerializeToUtf8Bytes(split.Audio, OperationFiles.Json));
            state = split.Main;
        }
        var saved = state with
        {
            Profiles = Profiles(state.Profiles, Out(values)), Held = Held(state.Held, Out(values)),
        };
        return JsonSerializer.SerializeToUtf8Bytes(saved, OperationFiles.Json);
    }
    private sealed record SavedAudio([property: JsonRequired] string Revision, string? After,
        [property: JsonRequired] TweakProfile[] Profiles, [property: JsonRequired] ControlHeld[] Held);
    private sealed record SavedJournal(string? After, [property: JsonRequired] ControlJournal Journal);
    private static bool Sound(TweakControlRead read) => read.Address.Kind == "audio-endpoint";
    private static HashSet<string> Settings(IEnumerable<TweakProfile> profiles) => profiles
        .SelectMany(profile => profile?.Controls ?? []).Where(claim => Sound(claim.Target))
        .Select(claim => claim.SettingId).ToHashSet(StringComparer.Ordinal);
    private static (TweakState Main, SavedAudio Audio)? Split(TweakState state)
    {
        var held = state.Controls ?? [];
        var settings = state.Profiles is null ? [] : Settings(state.Profiles);
        if (settings.Count == 0 && !held.Any(item => Sound(item.Original))) return null;
        TweakProfile Pick(TweakProfile profile, bool sound) => profile with
        {
            Selections = profile.Selections.Where(item => settings.Contains(item.SettingId) == sound).ToArray(),
            Claims = sound ? [] : profile.Claims,
            Controls = profile.Controls?.Where(claim => Sound(claim.Target) == sound).ToArray(),
        };
        bool Sounding(TweakProfile profile) => profile.Controls?.Any(claim => Sound(claim.Target)) == true;
        bool Empty(TweakProfile profile) =>
            profile.Selections.Length + profile.Claims.Length + profile.Controls!.Length == 0;
        var main = state.Profiles!.Select(profile => Sounding(profile) ? Pick(profile, false) : profile);
        var sounds = state.Profiles!.Where(Sounding).Select(profile => Pick(profile, true)).ToArray();
        var last = state.History?.LastOrDefault()?.OperationId;
        var audio = new SavedAudio(state.Revision, last, sounds, held.Where(item => Sound(item.Original)).ToArray());
        var kept = main.Where((profile, index) => !Sounding(state.Profiles![index]) || !Empty(profile)).ToArray();
        return (state with { Profiles = kept, Controls = held.Where(item => !Sound(item.Original)).ToArray() }, audio);
    }
    private static HashSet<string?>? Touched(TweakState state, string? revision, string? after)
    {
        if (state.Revision == revision) return [];
        var history = state.History ?? [];
        var at = after is null ? -1 : Array.FindIndex(history, entry => entry?.OperationId == after);
        var later = history.Skip(at + 1).Select(entry => entry?.ProfileId);
        return at < 0 ? null : later.ToHashSet(StringComparer.Ordinal);
    }
    private static TweakState Join(TweakState state, SavedAudio audio)
    {
        var touched = Touched(state, audio.Revision, audio.After);
        var profiles = state.Profiles.ToList();
        foreach (var sound in audio.Profiles)
        {
            var at = profiles.FindIndex(profile => profile?.Id == sound.Id);
            if (at < 0) profiles.Add(sound);
            else if (touched?.Contains(sound.Id) == false) profiles[at] = profiles[at] with
            {
                Selections = profiles[at].Selections.Concat(sound.Selections)
                    .OrderBy(item => item.SettingId, StringComparer.Ordinal)
                    .ThenBy(item => item.OptionId, StringComparer.Ordinal).ToArray(),
                Controls = (profiles[at].Controls ?? []).Concat(sound.Controls ?? [])
                    .OrderBy(claim => claim.SettingId, StringComparer.Ordinal).ToArray(),
            };
            else profiles.Add(sound with { Id = Free(sound.Id, profiles, audio.Profiles) });
        }
        return state with { Profiles = [.. profiles], Controls = [.. state.Controls ?? [], .. audio.Held] };
    }
    private static string Free(string id, List<TweakProfile> profiles, TweakProfile[] sounds)
    {
        for (var count = 1; ; count++)
        {
            var suffix = count == 1 ? " (audio)" : " (audio " + count + ")";
            var name = Cut(id, 100 - suffix.Length) + suffix;
            if (profiles.All(profile => profile?.Id != name) && sounds.All(sound => sound.Id != name)) return name;
        }
    }
    private static string Cut(string text, int limit)
    {
        var end = 0;
        while (end < text.Length)
        {
            var next = end + StringInfo.GetNextTextElementLength(text.AsSpan(end));
            if (next > limit) break;
            end = next;
        }
        return text[..end];
    }
    private static ControlJournal Part(ControlJournal journal, bool sound)
    {
        var plan = journal.Plan;
        var controls = plan.Controls!;
        var settings = Settings(plan.Profiles);
        bool Keep(TweakControlRead read) => Sound(read) == sound;
        bool Chosen(TweakSelection selection) => settings.Contains(selection.SettingId) == sound;
        var profiles = plan.Profiles.Select(profile => profile with
        {
            Selections = profile.Selections.Where(Chosen).ToArray(),
            Controls = profile.Controls?.Where(claim => Keep(claim.Target)).ToArray(),
        }).ToArray();
        var kept = controls with
        {
            Expected = controls.Expected.Where(Keep).ToArray(),
            Changes = controls.Changes.Where(change => Keep(change.Before)).ToArray(),
            Held = controls.Held.Where(item => Keep(item.Original)).ToArray(),
            Released = controls.Released?.Where(item => Keep(item.Held.Original)).ToArray(),
        };
        var attempted = controls.Changes.Take(journal.Attempted).Count(change => Keep(change.Before));
        var selections = plan.Selections.Where(Chosen).ToArray();
        var part = plan with { Selections = selections, Profiles = profiles, Controls = kept };
        return journal with { Attempted = attempted, Plan = part };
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
