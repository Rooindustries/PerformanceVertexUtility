using System.Buffers.Binary;
using System.Globalization;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.RegularExpressions;
using RooIndustries.Optimizer;

static class InventoryCapture
{
    public const int ClientBand = 26200;
    const int ControlBits = 0xBF3F;
    const uint MaskBits = 0xF01F01FF;
    static readonly JsonSerializerOptions Json = new(OperationFiles.Json) { WriteIndented = false, Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping };
    static readonly ControlAddress Features = new("windows-features", "system", "features");
    static readonly string[] HyperV = ["Microsoft-Hyper-V", "Microsoft-Hyper-V-Hypervisor", "Microsoft-Hyper-V-Management-Clients",
        "Microsoft-Hyper-V-Management-PowerShell", "Microsoft-Hyper-V-Services", "Microsoft-Hyper-V-Tools-All"];
    static readonly string[] Sids = ["S-1-1-0", "S-1-3-0", "S-1-3-1", "S-1-3-4", "S-1-5-4", "S-1-5-6", "S-1-5-11", "S-1-5-18", "S-1-5-19", "S-1-5-20",
        "S-1-5-32-544", "S-1-5-32-545", "S-1-5-32-547", "S-1-15-2-1", "S-1-15-2-2", "S-1-5-80-0", "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464"];
    static readonly Dictionary<string, string> Files = new()
    {
        ["store-search"] = "store.db", ["telemetry-consent"] = "wsqmcons.exe", ["compatibility-telemetry"] = "compattelrunner.exe",
        ["diagnostic-runner"] = "DiagTrackRunner.exe", ["application-telemetry"] = "aitagent.exe", ["device-census"] = "devicecensus.exe",
    };
    static readonly string[] FileErrors = ["Hard-linked file permissions require a separate review.", "File permission controls currently require NTFS.",
        "A complete, non-null file DACL is required."];
    static readonly string[] TaskErrors = ["The system cannot find the file specified. (0x80070002)", "The system cannot find the path specified. (0x80070003)"];
    sealed record Header(string Band, string Edition, string Build);
    sealed record Captured(ControlAddress Address, TweakControlRead? Read, string? Error);

    public static bool Server(string edition) => edition.StartsWith("Server", StringComparison.OrdinalIgnoreCase)
        && !edition.Equals("ServerRdsh", StringComparison.OrdinalIgnoreCase);

    public static string Band(string edition, int build) => Server(edition) ? "server" : (build > ClientBand ? "client above " : "client at or below ") + ClientBand;

    public static ControlAddress[] Addresses(TweakCatalog catalog) => catalog.Settings.SelectMany(setting => setting.Options).SelectMany(option => option.Controls ?? [])
        .Select(control => control.Address).Where(address => address.Kind is "service" or "scheduled-task" or "file-acl").DistinctBy(address => address.Key)
        .OrderBy(address => address.Key, StringComparer.Ordinal).Prepend(Features).ToArray();

    public static string[] Editions(string repo)
    {
        using var known = JsonDocument.Parse(File.ReadAllText(Path.Combine(repo, "backend/catalogs/windows-policy-editions.json")));
        return known.RootElement.GetProperty("knownEditions").EnumerateArray().Select(edition => edition.GetString()!).ToArray();
    }

    public static int Publish(Func<(string Path, string Text)> output)
    {
        string? created = null;
        try
        {
            var (path, text) = output();
            var bytes = Encoding.UTF8.GetBytes(text);
            using var file = File.OpenHandle(path, FileMode.CreateNew, FileAccess.Write);
            created = path;
            RandomAccess.Write(file, bytes, 0);
            return 0;
        }
        catch (Exception error)
        {
            var message = created is null ? error.Message
                : "Writing " + created + " failed (" + error.Message + "). Nothing was removed; the inventory check refuses a partial file.";
            Console.Error.WriteLine(Regex.Replace(message, @"[^\x20-\x7E]", match => "\\u" + ((int)match.Value[0]).ToString("x4")));
            return 1;
        }
    }

    public static string Canonicalize(TweakCatalog catalog, string[] editions, string text)
    {
        var lines = text.Split('\n');
        if (lines[^1].Length == 0) lines = lines[..^1];
        if (lines.Length == 0 || Parse<Header>(lines[0], 0) is not { Band: not null, Edition: not null, Build: not null } header) throw Refuse(0, "header");
        var written = Write(catalog, editions, header.Edition, header.Build, lines.Skip(1).Select((line, index) =>
            Parse<Captured>(line, index + 1) is { Address: { Kind: not null, Target: not null, Property: not null } } item ? (item.Address, item.Read, item.Error) : throw Refuse(index + 1, "address")));
        return written.StartsWith(JsonSerializer.Serialize(header, Json) + "\n", StringComparison.Ordinal) ? written : throw Refuse(0, "band");
    }

    public static string Write(TweakCatalog catalog, string[] editions, string edition, string build,
        IEnumerable<(ControlAddress Address, TweakControlRead? Read, string? Error)> captured)
    {
        if (!editions.Contains(edition, StringComparer.Ordinal)) throw Refuse(0, "edition");
        if (build.Split('.') is not [var major, var update] || !int.TryParse(major, NumberStyles.None, CultureInfo.InvariantCulture, out var number)
            || !uint.TryParse(update, NumberStyles.None, CultureInfo.InvariantCulture, out var revision)
            || number.ToString(CultureInfo.InvariantCulture) + "." + revision.ToString(CultureInfo.InvariantCulture) != build) throw Refuse(0, "build");
        var found = new Dictionary<string, (TweakControlRead? Read, string? Error)>(StringComparer.Ordinal);
        foreach (var item in captured)
            if (!found.TryAdd(item.Address.Key, (item.Read, item.Error))) throw new InvalidDataException("Two entries share one address, so nothing was written.");
        var requested = catalog.Settings.SelectMany(setting => setting.Options).SelectMany(option => option.Controls ?? []).Where(control => control.Address.Key == Features.Key)
            .SelectMany(control => control.Value.EnumerateObject()).Select(feature => feature.Name).Distinct(StringComparer.Ordinal).ToArray();
        var lines = new List<string> { JsonSerializer.Serialize(new Header(Band(edition, number), edition, build), Json) };
        foreach (var (address, index) in Addresses(catalog).Select((address, index) => (address, index + 1)))
        {
            if (!found.TryGetValue(address.Key, out var item) || (item.Read is null) == (item.Error is null)) throw Refuse(index, "address");
            try
            {
                lines.Add(item.Read is { } read ? JsonSerializer.Serialize(new { address, read = Read(address, read, requested, index) }, Json)
                    : JsonSerializer.Serialize(new { address, error = Error(address, item.Error!, index) }, Json));
            }
            catch (Exception error) when (error is not InvalidDataException) { throw Refuse(index, item.Read is null ? "error" : "read"); }
        }
        foreach (var (line, index) in lines.Select((line, index) => (line, index)))
            if (line.Any(character => character is < ' ' or > '~')) throw Refuse(index, "text");
        return string.Join("\n", lines) + "\n";
    }

    static T? Parse<T>(string line, int index)
    {
        try { return JsonSerializer.Deserialize<T>(line, OperationFiles.Json); }
        catch (JsonException) { throw Refuse(index, "entry"); }
    }

    static TweakControlRead Read(ControlAddress address, TweakControlRead read, string[] requested, int index)
    {
        JsonElement[]? allowed = null;
        Dictionary<string, string[]>? parents = null;
        JsonElement value;
        switch (address.Kind)
        {
            case "service" when address.Property == "startup":
                var codes = (read.AllowedValues ?? []).Select(item => item.ValueKind == JsonValueKind.Number && item.TryGetUInt32(out var code) ? code : uint.MaxValue).ToArray();
                if (!codes.SequenceEqual([2u, 3u, 4u]) && !codes.SequenceEqual([0u, 1u, 2u, 3u, 4u]) || read.Value.ValueKind != JsonValueKind.Number
                    || !read.Value.TryGetUInt32(out var start) || !codes.Contains(start)) throw Refuse(index, "value");
                allowed = codes.Select(ControlValues.From).ToArray();
                value = ControlValues.From(start);
                break;
            case "service" or "scheduled-task":
                value = read.Value.ValueKind is JsonValueKind.True or JsonValueKind.False ? ControlValues.From(read.Value.GetBoolean()) : throw Refuse(index, "value");
                break;
            case "file-acl":
                value = Permissions(read.Value, index);
                break;
            default:
                (value, parents) = FeatureStates(read, requested, index);
                break;
        }
        var identity = address.Kind switch
        {
            "service" => "service:" + address.Target.ToUpperInvariant() + ":" + address.Property,
            "scheduled-task" => "scheduled-task:" + address.Target.ToUpperInvariant(),
            "file-acl" => "file-acl:" + address.Target,
            _ => address.Key,
        };
        return new(address, identity, "captured", value, null, allowed, parents, address.Kind == "windows-features" && read.RestartPending);
    }

    static (JsonElement, Dictionary<string, string[]>) FeatureStates(TweakControlRead read, string[] requested, int index)
    {
        if (read.Value.ValueKind != JsonValueKind.Object || read.Parents is null) throw Refuse(index, "value");
        var states = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var feature in read.Value.EnumerateObject())
            if (feature.Value.ValueKind != JsonValueKind.String || feature.Value.GetString() is not ("Enabled" or "Disabled" or "DisabledWithPayloadRemoved")
                || !states.TryAdd(feature.Name, feature.Value.GetString()!)) throw Refuse(index, "value");
        if (read.Parents.Any(item => !states.ContainsKey(item.Key) || item.Value is null || item.Value.Any(parent => parent is null))) throw Refuse(index, "parents");
        var kept = new SortedSet<string>(StringComparer.Ordinal);
        try
        {
            foreach (var name in requested.Where(states.ContainsKey))
                kept.UnionWith(WindowsFeatures.Expand(read, ControlValues.From(new Dictionary<string, string> { [name] = "Enabled" }), true).EnumerateObject().Select(item => item.Name));
        }
        catch (InvalidDataException) { throw Refuse(index, "parents"); }
        if (kept.Any(name => !requested.Contains(name) && !HyperV.Contains(name))) throw Refuse(index, "parents");
        return (ControlValues.From(kept.ToDictionary(name => name, name => states[name])),
            kept.ToDictionary(name => name, name => read.Parents[name].Distinct().Order(StringComparer.Ordinal).ToArray()));
    }

    static JsonElement Permissions(JsonElement value, int index)
    {
        if (value.ValueKind != JsonValueKind.Object || !value.EnumerateObject().Select(item => item.Name).Order(StringComparer.Ordinal).SequenceEqual(["dacl", "flags", "group", "owner"]))
            throw Refuse(index, "value");
        var flags = value.GetProperty("flags").GetUInt16();
        if ((flags & ~ControlBits) != 0 || (flags & 4) == 0) throw Refuse(index, "value");
        var accounts = new Dictionary<string, string>(StringComparer.Ordinal);
        var owner = Sid(value.GetProperty("owner").GetString()!, accounts, index);
        var group = Sid(value.GetProperty("group").GetString()!, accounts, index);
        var data = Convert.FromBase64String(value.GetProperty("dacl").GetString()!);
        var size = data.Length < 8 ? 0 : BinaryPrimitives.ReadUInt16LittleEndian(data.AsSpan(2));
        if (size < 8 || size > data.Length || data[0] is not (2 or 4)) throw Refuse(index, "value");
        var count = BinaryPrimitives.ReadUInt16LittleEndian(data.AsSpan(4));
        var aces = new List<byte>();
        for (int remaining = count, offset = 8; remaining > 0; remaining--)
        {
            var length = offset + 8 > size ? 0 : BinaryPrimitives.ReadUInt16LittleEndian(data.AsSpan(offset + 2));
            if (length < 16 || offset + length > size || data[offset] > 1 || (data[offset + 1] & ~0x1F) != 0
                || (BinaryPrimitives.ReadUInt32LittleEndian(data.AsSpan(offset + 4)) & ~MaskBits) != 0) throw Refuse(index, "value");
            var sid = SidBytes(Sid(SidText(data, offset + 8, offset + length, index), accounts, index));
            aces.AddRange([data[offset], data[offset + 1], .. BitConverter.GetBytes((ushort)(8 + sid.Length)), .. data.AsSpan(offset + 4, 4).ToArray(), .. sid]);
            offset += length;
        }
        byte[] acl = [data[0], 0, .. BitConverter.GetBytes((ushort)(8 + aces.Count)), .. BitConverter.GetBytes(count), 0, 0, .. aces];
        return ControlValues.From(new { owner, group, flags, dacl = Convert.ToBase64String(acl) });
    }

    static string SidText(byte[] data, int start, int end, int index)
    {
        if (end - start < 8 || data[start] != 1 || data[start + 1] is 0 or > 15 || end - start < 8 + 4 * data[start + 1]) throw Refuse(index, "value");
        var authority = data.Skip(start + 2).Take(6).Aggregate(0UL, (total, item) => total << 8 | item);
        return "S-1-" + authority + string.Concat(Enumerable.Range(0, data[start + 1]).Select(item => "-" + BinaryPrimitives.ReadUInt32LittleEndian(data.AsSpan(start + 8 + 4 * item))));
    }

    static byte[] SidBytes(string text)
    {
        var numbers = text.Split('-').Skip(2).Select(part => ulong.Parse(part, CultureInfo.InvariantCulture)).ToArray();
        return [1, (byte)(numbers.Length - 1), .. BitConverter.GetBytes(numbers[0]).Take(6).Reverse(), .. numbers.Skip(1).SelectMany(sub => BitConverter.GetBytes((uint)sub))];
    }

    static string Sid(string text, Dictionary<string, string> accounts, int index)
    {
        var parts = text.Split('-');
        var numbers = parts.Skip(2).Select(part => ulong.TryParse(part, NumberStyles.None, CultureInfo.InvariantCulture, out var number)
            && number.ToString(CultureInfo.InvariantCulture) == part ? number : ulong.MaxValue).ToArray();
        if (parts is not ["S", "1", ..] || numbers.Length is < 2 or > 16 || numbers[0] > 0xFFFFFFFFFFFF || numbers.Skip(1).Any(sub => sub > uint.MaxValue)) throw Refuse(index, "value");
        if (numbers is not ([5UL, 21UL, _, _, _, _] or [12UL, 1UL, _, _, _, _])) return Sids.Contains(text) ? text : throw Refuse(index, "value");
        if (!accounts.TryGetValue(text, out var placeholder)) accounts[text] = placeholder = "S-1-5-21-0-0-0-" + (1000 + accounts.Count);
        return placeholder;
    }

    static string Error(ControlAddress address, string error, int index)
    {
        var target = address.Target;
        string[] known = address.Kind switch
        {
            "service" => ["This is a Windows driver. It cannot be started or stopped while Windows is running: " + target,
                "Windows doesn't let administrators change the " + address.Property.Replace('-', ' ') + " of this service: " + target,
                "The service is transitioning. Try again after it settles: " + target, "The service has a startup value that its service type cannot restore through Windows APIs."],
            "scheduled-task" => TaskErrors,
            "file-acl" => [.. FileErrors, .. Files.Where(file => file.Key == target).Select(file => file.Value + " is not installed on this PC.")],
            _ => [],
        };
        if (known.Contains(error, StringComparer.Ordinal)) return error;
        string[] operations = ["OpenSCManager", "OpenService(" + target + ")", "QueryServiceConfig(size)", "QueryServiceConfig", "QueryServiceConfig2(delayed start)", "QueryServiceStatus"];
        var failed = Regex.Match(error, @"^(.+) failed \(Win32 (-?[0-9]{1,10})\)\.\z");
        return address.Kind == "service" && failed.Success && operations.Contains(failed.Groups[1].Value, StringComparer.Ordinal)
            && int.TryParse(failed.Groups[2].Value, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out var code)
            ? failed.Groups[1].Value + " failed (Win32 " + code.ToString(CultureInfo.InvariantCulture) + ")." : throw Refuse(index, "error");
    }

    static InvalidDataException Refuse(int index, string field) =>
        new("Entry " + index + " field " + field + " holds a value the capture cannot publish, so nothing was written.");
}
