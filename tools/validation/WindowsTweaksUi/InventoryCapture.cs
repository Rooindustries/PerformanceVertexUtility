using System.Globalization;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.RegularExpressions;
using RooIndustries.Optimizer;

static class InventoryCapture
{
    public const int ClientBand = 26200;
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

    public static string Canonicalize(string repo, string[] lines)
    {
        var catalog = OperationFiles.Read<TweakCatalog>(Path.Combine(repo, "backend/catalogs/windows-tweaks.json"));
        using var known = JsonDocument.Parse(File.ReadAllText(Path.Combine(repo, "backend/catalogs/windows-policy-editions.json")));
        var header = JsonSerializer.Deserialize<Header>(lines[0], OperationFiles.Json) ?? throw Refuse(0, "header");
        var text = Write(catalog, known.RootElement.GetProperty("knownEditions").EnumerateArray().Select(edition => edition.GetString()!).ToArray(), header.Edition, header.Build,
            lines.Skip(1).Select(line => JsonSerializer.Deserialize<Captured>(line, OperationFiles.Json)!).Select(item => (item.Address, item.Read, item.Error)));
        return text.StartsWith(JsonSerializer.Serialize(header, Json) + "\n", StringComparison.Ordinal) ? text : throw Refuse(0, "band");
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
            lines.Add(item.Read is { } read ? JsonSerializer.Serialize(new { address, read = Read(address, read, requested, index) }, Json)
                : JsonSerializer.Serialize(new { address, error = Error(address, item.Error!, index) }, Json));
        }
        return string.Join("\n", lines) + "\n";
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
        var next = new Queue<string>(requested.Where(states.ContainsKey));
        if (next.Contains("Microsoft-Hyper-V-All"))
            foreach (var name in read.Parents.Keys.Where(name => name.StartsWith("Microsoft-Hyper-V", StringComparison.Ordinal))) next.Enqueue(name);
        var kept = new SortedSet<string>(StringComparer.Ordinal);
        while (next.TryDequeue(out var name))
            if (kept.Add(name)) foreach (var parent in read.Parents.GetValueOrDefault(name) ?? []) next.Enqueue(parent);
        if (kept.Any(name => !requested.Contains(name) && !HyperV.Contains(name))) throw Refuse(index, "parents");
        return (ControlValues.From(kept.Where(states.ContainsKey).ToDictionary(name => name, name => states[name])),
            kept.Where(read.Parents.ContainsKey).ToDictionary(name => name, name => read.Parents[name].Distinct().Order(StringComparer.Ordinal).ToArray()));
    }

    static JsonElement Permissions(JsonElement value, int index)
    {
        try
        {
            if (value.ValueKind != JsonValueKind.Object || !value.EnumerateObject().Select(item => item.Name).Order(StringComparer.Ordinal).SequenceEqual(["dacl", "flags", "group", "owner"]))
                throw Refuse(index, "value");
            var flags = value.GetProperty("flags").GetUInt16();
            var source = new RawAcl(Convert.FromBase64String(value.GetProperty("dacl").GetString()!), 0);
            if (source.Revision is not (2 or 4)) throw Refuse(index, "value");
            var acl = new RawAcl(source.Revision, source.Count);
            for (var position = 0; position < source.Count; position++)
            {
                if (source[position] is not CommonAce { IsCallback: false, OpaqueLength: 0, AceQualifier: AceQualifier.AccessAllowed or AceQualifier.AccessDenied } ace)
                    throw Refuse(index, "value");
                acl.InsertAce(position, new CommonAce(ace.AceFlags, ace.AceQualifier, ace.AccessMask, new SecurityIdentifier(Sid(ace.SecurityIdentifier.Value, index)), false, null));
            }
            var bytes = new byte[acl.BinaryLength];
            acl.GetBinaryForm(bytes, 0);
            return ControlValues.From(new { owner = Sid(value.GetProperty("owner").GetString()!, index), group = Sid(value.GetProperty("group").GetString()!, index),
                flags, dacl = Convert.ToBase64String(bytes) });
        }
        catch (Exception error) when (error is not InvalidDataException) { throw Refuse(index, "value"); }
    }

    static string Sid(string value, int index)
    {
        var sid = new SecurityIdentifier(value).Value;
        var text = sid.StartsWith("S-1-12-", StringComparison.Ordinal) || new SecurityIdentifier(sid).IsAccountSid() ? "S-1-5-21-0-0-0-" + sid[(sid.LastIndexOf('-') + 1)..] : sid;
        return Sids.Contains(text) || Regex.IsMatch(text, "^S-1-5-21-0-0-0-(0|[1-9][0-9]{0,9})$") ? text : throw Refuse(index, "value");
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
        var failed = Regex.Match(error, @"^(.+) failed \(Win32 (-?[0-9]{1,10})\)\.$");
        return address.Kind == "service" && failed.Success && operations.Contains(failed.Groups[1].Value, StringComparer.Ordinal)
            && int.TryParse(failed.Groups[2].Value, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out var code)
            ? failed.Groups[1].Value + " failed (Win32 " + code.ToString(CultureInfo.InvariantCulture) + ")." : throw Refuse(index, "error");
    }

    static InvalidDataException Refuse(int index, string field) =>
        new("Entry " + index + " field " + field + " holds a value the capture cannot publish, so nothing was written.");
}
