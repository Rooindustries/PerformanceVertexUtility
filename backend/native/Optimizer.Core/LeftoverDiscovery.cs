#nullable enable
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;

namespace RooIndustries.Optimizer;

public sealed record CleanupApplication
{
    public required string AppId { get; init; }
    public required string DisplayName { get; init; }
    public required string? Publisher { get; init; }
    public required string? InstallLocation { get; init; }
    public required string? PackageFamilyName { get; init; }
    public string[]? CommandPaths { get; init; }
    public string? DisplayIcon { get; init; }
    public string? UninstallKeyName { get; init; }
    public string? SettingsIdentifier { get; init; }
    public string? Registration { get; init; }
    public string? Fingerprint { get; init; }
    public string? ExternalLocation { get; init; }

    public static CleanupApplication[] Peers(IEnumerable<CleanupApplication> installed, IEnumerable<CleanupApplication> saved) =>
        installed.Concat(saved.Select(app => app with { Registration = null, Fingerprint = null })).Distinct().ToArray();
}

public sealed class LeftoverCandidate
{
    public required string ItemId { get; init; }
    public required string Kind { get; init; }
    public required string Target { get; init; }
    public RegistryAddress? Registry { get; init; }
    public required bool? Exists { get; set; }
    public required List<string> Evidence { get; init; }
    public required List<string> SharedOwners { get; init; }
    public required bool Protected { get; set; }
    public required bool UserData { get; init; }
    public bool OwnershipComplete { get; set; } = true;
    public string? Error { get; set; }
}

public sealed record LeftoverDiscoveryResult(string AppId, bool Complete, LeftoverCandidate[] Candidates, string[] Errors, int RegistryKeysVisited);

public sealed class LeftoverDiscovery
{
    private const int RegistryKeyLimit = 1000000;
    private const string RegistryLimitMessage = "Registry scan reached its key limit. Completed subtrees remain available for review.";
    private readonly CleanupApplication _app;
    private readonly CleanupApplication[] _peers;
    private readonly HashSet<string> _names;
    private readonly (CleanupApplication App, HashSet<string> Names)[] _peerNames;
    private readonly (string Name, CleanupPath Path)[] _peerPaths;
    private readonly (string Name, string? Hive, string KeyPath)[] _peerSettings;
    private readonly List<string> _unprovedOwners = [];
    private readonly CleanupPath? _installPath;
    private readonly Dictionary<string, LeftoverCandidate> _found = new(StringComparer.OrdinalIgnoreCase);
    private readonly List<string> _errors = [];
    private readonly Dictionary<string, HashSet<string>> _registryOwners = new(StringComparer.OrdinalIgnoreCase);
    private readonly Dictionary<string, string> _nativeNames = new(StringComparer.OrdinalIgnoreCase);
    private readonly List<RegistryAddress> _incomplete = [];
    private int _visited;
    private bool _valueOnly;

    public LeftoverDiscovery(CleanupApplication application, IEnumerable<CleanupApplication> otherApplications)
    {
        if (string.IsNullOrWhiteSpace(application.AppId) || string.IsNullOrWhiteSpace(application.DisplayName)) throw new InvalidDataException("A named app identity is required for leftover discovery.");
        _app = application;
        _peers = otherApplications.Where(app => app.AppId != application.AppId).ToArray();
        _names = NameKeys(application.DisplayName);
        _peerNames = _peers.Select(peer => (peer, PeerNames(peer))).ToArray();
        _peerPaths = _peers.SelectMany(peer => OwnedLocations(peer).Select(location => (peer.DisplayName, Path: location)))
            .Where(peer => !string.IsNullOrWhiteSpace(peer.Path.Lexical)).ToArray();
        _peerSettings = _peers.SelectMany(peer => (peer.SettingsIdentifier ?? "").Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
            .SelectMany(entry => SettingsKeys(peer.DisplayName, entry))).ToArray();
        foreach (var peer in _peerPaths)
            if (peer.Path.Walk is not (NativeFiles.PathWalk.Local or NativeFiles.PathWalk.Absent)) _unprovedOwners.Add(peer.Name);
        var install = string.IsNullOrWhiteSpace(application.InstallLocation) ? null : new CleanupPath(application.InstallLocation);
        _installPath = install is null || string.IsNullOrWhiteSpace(install.Lexical) || install.Forms.Any(MicrosoftOwnedForm) ? null : install;
    }

    public LeftoverDiscoveryResult Scan(CancellationToken cancellationToken, IEnumerable<string>? fileRoots = null,
        IEnumerable<RegistryAddress>? registryRoots = null)
    {
        _found.Clear(); _errors.Clear(); _registryOwners.Clear(); _nativeNames.Clear(); _incomplete.Clear(); _visited = 0;
        var published = string.IsNullOrWhiteSpace(_app.InstallLocation) ? "" : CleanupPath.Normalize(_app.InstallLocation);
        if (Path.IsPathFullyQualified(published)) AddFile(published, "Published installation location", false);
        var roots = fileRoots?.ToArray() ?? new[]
        {
            RuntimeEnvironment.LocalAppData,
            RuntimeEnvironment.RoamingAppData,
            Path.Combine(RuntimeEnvironment.Profile, "AppData", "LocalLow"),
            Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData),
            Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),
            Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86),
        };
        foreach (var root in roots.Where(path => !string.IsNullOrWhiteSpace(path)).Distinct(StringComparer.OrdinalIgnoreCase))
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (root.StartsWith(@"\\") || !Path.IsPathFullyQualified(root))
            {
                _errors.Add(root + ": not scanned because this folder is not on a local fixed drive.");
                continue;
            }
            var resolvedRoot = NativeFiles.ResolvedPath(root);
            if (resolvedRoot.Walk == NativeFiles.PathWalk.Absent) continue;
            if (resolvedRoot.Path is null) { _errors.Add(root + ": not scanned because this folder is not on a local fixed drive."); continue; }
            SearchFolders(root, 0, cancellationToken);
        }
        if (!string.IsNullOrWhiteSpace(_app.PackageFamilyName))
            AddFile(Path.Combine(RuntimeEnvironment.LocalAppData, "Packages", _app.PackageFamilyName), "Exact package-family data directory", true);
        var scopes = registryRoots?.ToArray() ?? new[]
        {
            new RegistryAddress("CurrentUser", "Registry64", "Software", "key", null),
            new RegistryAddress("CurrentUser", "Registry32", "Software\\Classes", "key", null),
            new RegistryAddress("LocalMachine", "Registry64", "Software", "key", null),
            new RegistryAddress("LocalMachine", "Registry32", "Software", "key", null),
        };
        foreach (var scope in scopes)
        {
            cancellationToken.ThrowIfCancellationRequested();
            SearchRegistry(scope, cancellationToken);
        }
        foreach (var parent in _found.Values.Where(item => item.Registry?.Kind == "key"))
        {
            foreach (var child in _registryOwners.Where(pair => Within(pair.Key, _nativeNames[parent.ItemId])))
                foreach (var owner in child.Value) if (!parent.SharedOwners.Contains(owner)) parent.SharedOwners.Add(owner);
            parent.OwnershipComplete &= !_incomplete.Any(address => address.Hive == parent.Registry!.Hive &&
                (address.View == parent.Registry.View || address.Hive == "CurrentUser") &&
                (Within(address.KeyPath, parent.Registry.KeyPath) || Within(parent.Registry.KeyPath, address.KeyPath)));
        }
        return new(_app.AppId, _errors.Count == 0, _found.Values.OrderBy(item => item.Kind).ThenBy(item => item.Target, StringComparer.OrdinalIgnoreCase).ToArray(), _errors.ToArray(), _visited);
    }

    private void SearchFolders(string root, int depth, CancellationToken cancellationToken)
    {
        try
        {
            foreach (var entry in NativeFiles.ReadDirectory(root))
            {
                cancellationToken.ThrowIfCancellationRequested();
                if ((entry.Attributes & FileAttributes.Directory) == 0) continue;
                try { FileLease.RequireComponent(entry.Name); }
                catch (InvalidDataException error) { _errors.Add(Path.Combine(root, entry.Name) + ": " + error.Message); continue; }
                var name = entry.Name;
                var directory = Path.Combine(root, name);
                var match = _names.Contains(Compact(name));
                if (match) AddFile(directory, "Directory name matches the selected product", true);
                var publisher = !string.IsNullOrWhiteSpace(_app.Publisher) && NameKeys(_app.Publisher).Contains(Compact(name));
                if (depth == 0 && (publisher || name.Equals("Programs", StringComparison.OrdinalIgnoreCase)))
                {
                    if ((entry.Attributes & FileAttributes.ReparsePoint) == 0) SearchFolders(directory, 1, cancellationToken);
                }
            }
        }
        catch (OperationCanceledException) { throw; }
        catch (DirectoryNotFoundException) { }
        catch (FileNotFoundException) { }
        catch (Exception error) { _errors.Add(root + ": " + error.Message); }
    }

    private void AddFile(string path, string evidence, bool userData)
    {
        try
        {
            path = FileLease.NormalizePath(path);
            if (MicrosoftOwnedPath(path)) return;
            var resolved = NativeFiles.ResolvedPath(path);
            if (resolved.Path is null)
            {
                if (resolved.Walk != NativeFiles.PathWalk.Absent) _errors.Add(path + ": ownership could not be checked safely.");
                return;
            }
            var attributes = resolved.Attributes;
            var id = Id("path", path);
            if (_found.TryGetValue(id, out var present)) { if (!present.Evidence.Contains(evidence)) present.Evidence.Add(evidence); return; }
            var owners = FileOwners(path);
            var protectedPath = FileCleanupEngine.IsProtectedPath(path) || (attributes & FileAttributes.ReparsePoint) != 0;
            _found.Add(id, new()
            {
                ItemId = id, Kind = (attributes & FileAttributes.Directory) != 0 ? "folder" : "file", Target = path, Exists = true,
                Evidence = EvidenceFor(evidence), SharedOwners = owners, Protected = protectedPath, UserData = userData, OwnershipComplete = _unprovedOwners.Count == 0,
            });
        }
        catch (DirectoryNotFoundException) { }
        catch (FileNotFoundException) { }
        catch (Exception error) { _errors.Add(path + ": " + error.Message); }
    }

    internal void RequireFileOwnership(IEnumerable<string> paths)
    {
        foreach (var path in paths)
        {
            var resolved = NativeFiles.ResolvedPath(path);
            if (resolved.Walk == NativeFiles.PathWalk.Absent) continue;
            if (resolved.Path is null || _unprovedOwners.Count != 0 || FileOwners(path).Count != 0)
                throw new InvalidDataException("This leftover is protected, shared or has incomplete ownership evidence: " + path);
        }
    }

    internal void RequireRegistryOwnership(IEnumerable<LeftoverCandidate> items)
    {
        foreach (var item in items)
        {
            var address = item.Registry!;
            _valueOnly = address.Kind == "value";
            try
            {
                var current = Scan(CancellationToken.None, [], [address with { Kind = "key", ValueName = null }]).Candidates.SingleOrDefault(found => found.ItemId == item.ItemId);
                if (current is null ? RegistryNative.Capture(address).Exists : current.Protected || current.SharedOwners.Count != 0 || !current.OwnershipComplete)
                    throw new InvalidDataException("This leftover is protected, shared or has incomplete ownership evidence: " + item.Target);
            }
            finally { _valueOnly = false; }
        }
    }

    private List<string> FileOwners(string path)
    {
        var target = new CleanupPath(path);
        return _peers.Where(peer => NameKeys(peer.DisplayName).Overlaps(_names) ||
            !string.IsNullOrWhiteSpace(_app.PackageFamilyName) && peer.PackageFamilyName == _app.PackageFamilyName).Select(peer => peer.DisplayName)
            .Concat(_peerPaths.Where(peer => peer.Path.Overlaps(target)).Select(peer => peer.Name)).Distinct().ToList();
    }

    private void SearchRegistry(RegistryAddress scope, CancellationToken cancellationToken)
    {
        try
        {
            using var handle = RegistryNative.OpenRead(scope);
            if (handle is not null) VisitRegistry(scope, handle, 0, cancellationToken);
        }
        catch (OperationCanceledException) { throw; }
        catch (Exception error) { _errors.Add(scope.Hive + "\\" + scope.KeyPath + ": " + error.Message); _incomplete.Add(scope); }
    }

    private void VisitRegistry(RegistryAddress address, SafeRegistryHandle handle, int depth, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (_visited >= RegistryKeyLimit)
        {
            if (!_errors.Contains(RegistryLimitMessage)) _errors.Add(RegistryLimitMessage);
            _incomplete.Add(address);
            return;
        }
        _visited++;
        try
        {
            if (WindowsOwned(address.KeyPath) || MicrosoftOwned(address.KeyPath))
            {
                var windowsName = RegistryNative.NativeName(handle);
                if (_registryOwners.TryGetValue(windowsName, out var windowsOwners)) windowsOwners.Add("Windows");
                else _registryOwners.Add(windowsName, new(StringComparer.OrdinalIgnoreCase) { "Windows" });
                return;
            }
            using var key = RegistryKey.FromHandle(handle, address.View == "Registry32" ? RegistryView.Registry32 : RegistryView.Registry64);
            var leaf = Compact(address.KeyPath.Split('\\')[^1]);
            var productNameMatch = _names.Contains(leaf);
            var nativeName = RegistryNative.NativeName(handle);
            var referencedOwners = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (var peer in _peerNames.Where(peer => peer.Names.Contains(leaf))) referencedOwners.Add(peer.App.DisplayName);
            var declared = _peerSettings.Where(key => (key.Hive is null || key.Hive == address.Hive) && Within(address.KeyPath, key.KeyPath)).Select(key => key.Name).ToList();
            referencedOwners.UnionWith(declared);
            if (productNameMatch) AddRegistry(address, nativeName, "Key name matches the selected product; review its subtree ownership", _peerNames.Where(peer => peer.Names.Overlaps(_names)).Select(peer => peer.App.DisplayName).ToList());
            foreach (var valueName in key.GetValueNames())
            {
                var data = key.GetValue(valueName, null, RegistryValueOptions.DoNotExpandEnvironmentNames);
                var strings = (data switch { string text => new[] { text }, string[] list => list, _ => [] }).Select(RuntimeEnvironment.ExpandUserVariables).ToArray();
                if (strings.Length == 0) continue;
                var owners = _peerPaths.Where(peer => strings.Any(peer.Path.PossiblyReferencedBy)).Select(peer => peer.Name).Concat(declared).Distinct().ToList();
                foreach (var owner in owners) referencedOwners.Add(owner);
                if (_installPath is null || !strings.Any(_installPath.ReferencedBy)) continue;
                AddRegistry(address with { Kind = "value", ValueName = valueName }, nativeName, "Value references the selected installation path", owners);
            }
            if (referencedOwners.Count != 0)
            {
                if (_registryOwners.TryGetValue(nativeName, out var existingOwners)) existingOwners.UnionWith(referencedOwners);
                else _registryOwners.Add(nativeName, referencedOwners);
            }
            if (_valueOnly) return;
            var children = key.GetSubKeyNames();
            if (depth >= 64 && children.Length != 0)
            {
                _errors.Add(address.Hive + "\\" + address.KeyPath + ": scan depth limit reached.");
                _incomplete.Add(address);
                return;
            }
            foreach (var name in children)
            {
                cancellationToken.ThrowIfCancellationRequested();
                var childAddress = address with { KeyPath = address.KeyPath + "\\" + name };
                if (_visited >= RegistryKeyLimit)
                {
                    if (!_errors.Contains(RegistryLimitMessage)) _errors.Add(RegistryLimitMessage);
                    _incomplete.Add(childAddress);
                    continue;
                }
                try
                {
                    using var child = RegistryNative.OpenReadChild(handle, name, address.View);
                    if (child is not null) VisitRegistry(childAddress, child, depth + 1, cancellationToken);
                }
                catch (OperationCanceledException) { throw; }
                catch (Exception error) { _errors.Add(address.Hive + "\\" + childAddress.KeyPath + ": " + error.Message); _incomplete.Add(childAddress); }
            }
        }
        catch (OperationCanceledException) { throw; }
        catch (Exception error) { _errors.Add(address.Hive + "\\" + address.KeyPath + ": " + error.Message); _incomplete.Add(address); }
    }

    private void AddRegistry(RegistryAddress address, string nativeName, string evidence, List<string> owners)
    {
        var identity = nativeName + "|" + address.Kind + "|" + address.ValueName;
        var id = Id("registry", identity);
        _nativeNames[id] = nativeName;
        if (_found.TryGetValue(id, out var current))
        {
            if (!current.Evidence.Contains(evidence)) current.Evidence.Add(evidence);
            foreach (var owner in owners) if (!current.SharedOwners.Contains(owner)) current.SharedOwners.Add(owner);
            return;
        }
        var protectedKey = false;
        try { address.RequireDeletionScope(); } catch (InvalidDataException) { protectedKey = true; }
        _found.Add(id, new()
        {
            ItemId = id, Kind = address.Kind == "key" ? "registryKey" : "registryValue", Registry = address,
            Target = address.Hive + "\\" + address.KeyPath + (address.Kind == "value" ? " :: " + (address.ValueName == "" ? "(Default)" : address.ValueName) : ""),
            Exists = true, Evidence = EvidenceFor(evidence), SharedOwners = owners, Protected = protectedKey, UserData = true, OwnershipComplete = _unprovedOwners.Count == 0,
        });
    }

    private static HashSet<string> PeerNames(CleanupApplication peer)
    {
        var key = peer.UninstallKeyName ?? "";
        return NameKeys(peer.DisplayName).Concat(NameKeys(key)).Concat(NameKeys(Regex.Replace(key, "_is1$", "", RegexOptions.IgnoreCase)))
            .ToHashSet(StringComparer.OrdinalIgnoreCase);
    }

    private static IEnumerable<CleanupPath> OwnedLocations(CleanupApplication app)
    {
        var icon = app.DisplayIcon is null ? "" : CleanupPath.Normalize(Regex.Replace(app.DisplayIcon, @",\s*-?\d+\s*$", ""));
        var named = new[] { Path.IsPathFullyQualified(icon) ? icon : null }.Concat(app.CommandPaths ?? []).OfType<string>()
            .Where(path => !string.IsNullOrWhiteSpace(path)).Select(path => new CleanupPath(path)).Where(path => path.Walk != NativeFiles.PathWalk.OffComputer);
        return new[] { app.InstallLocation, app.ExternalLocation }.Where(location => !string.IsNullOrWhiteSpace(location))
            .Select(location => new CleanupPath(location!)).Concat(named);
    }

    private static IEnumerable<(string Name, string? Hive, string KeyPath)> SettingsKeys(string name, string entry)
    {
        var parts = entry.Trim('\\').Split('\\', 2);
        var hive = parts[0].ToUpperInvariant() switch { "HKCU" or "HKEY_CURRENT_USER" => "CurrentUser", "HKLM" or "HKEY_LOCAL_MACHINE" => "LocalMachine", _ => null };
        if (hive is not null) return [(name, hive, parts.Length == 2 ? parts[1] : "")];
        return [(name, null, entry.Trim('\\')), (name, null, "Software\\" + entry.Trim('\\'))];
    }

    private List<string> EvidenceFor(string evidence) => [evidence, .. _unprovedOwners.Distinct().Select(name => "Ownership could not be checked for installed app: " + name)];

    private string Id(string kind, string path) => kind + ":" + Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(_app.AppId + "|" + path.ToUpperInvariant())));
    private static bool Within(string path, string root) => !string.IsNullOrWhiteSpace(root) && (string.Equals(path.TrimEnd('\\'), root.TrimEnd('\\'), StringComparison.OrdinalIgnoreCase) || path.StartsWith(root.TrimEnd('\\') + "\\", StringComparison.OrdinalIgnoreCase));
    private static string Compact(string text) => new(text.Where(character => char.IsLetterOrDigit(character) || character is '+' or '#' or '&').Select(char.ToLowerInvariant).ToArray());
    private static bool MicrosoftOwned(string keyPath) => keyPath.Split('\\').Any(segment => segment.Equals("Microsoft", StringComparison.OrdinalIgnoreCase));
    private static bool WindowsOwned(string keyPath)
    {
        var segments = keyPath.Split('\\');
        string[] shared = ["Policies", "PolicyManager"];
        string[] software = ["Clients", "RegisteredApplications", "ODBC", "DefaultUserEnvironment", "OpenSSH"];
        string[] classes = ["CLSID", "Interface", "TypeLib", "AppID", "Installer", "Folder", "Directory", "Drive", "Unknown", "*", "AllFilesystemObjects", "SystemFileAssociations", "Local Settings"];
        for (var index = 0; index < segments.Length; index++)
        {
            if (shared.Contains(segments[index], StringComparer.OrdinalIgnoreCase)) return true;
            var parent = index == 0 ? "" : segments[index - 1];
            if ((parent.Equals("Software", StringComparison.OrdinalIgnoreCase) || parent.Equals("WOW6432Node", StringComparison.OrdinalIgnoreCase)) && software.Contains(segments[index], StringComparer.OrdinalIgnoreCase)) return true;
            if (parent.Equals("Classes", StringComparison.OrdinalIgnoreCase) && classes.Contains(segments[index], StringComparer.OrdinalIgnoreCase)) return true;
        }
        return false;
    }
    internal static bool MicrosoftOwnedPath(string path) => new CleanupPath(path).Forms.Any(MicrosoftOwnedForm);

    private static bool MicrosoftOwnedForm(string path)
    {
        if (Within(path, Environment.GetFolderPath(Environment.SpecialFolder.Windows))) return true;
        var profile = RuntimeEnvironment.Profile;
        if (!string.IsNullOrWhiteSpace(profile) && Within(path, Path.Combine(profile, "AppData", "LocalLow", "Microsoft"))) return true;
        var packages = Path.Combine(RuntimeEnvironment.LocalAppData, "Packages").TrimEnd('\\');
        if (path.StartsWith(packages + "\\", StringComparison.OrdinalIgnoreCase))
        {
            var family = path[(packages.Length + 1)..].Split('\\')[0];
            if (family.EndsWith("_8wekyb3d8bbwe", StringComparison.OrdinalIgnoreCase) || family.EndsWith("_cw5n1h2txyewy", StringComparison.OrdinalIgnoreCase)) return true;
        }
        foreach (var folder in new[] { Environment.SpecialFolder.CommonApplicationData, Environment.SpecialFolder.LocalApplicationData, Environment.SpecialFolder.ApplicationData })
        {
            var root = folder == Environment.SpecialFolder.LocalApplicationData ? RuntimeEnvironment.LocalAppData : folder == Environment.SpecialFolder.ApplicationData ? RuntimeEnvironment.RoamingAppData : Environment.GetFolderPath(folder);
            if (!string.IsNullOrWhiteSpace(root) && Within(path, Path.Combine(root, "Microsoft"))) return true;
        }
        foreach (var folder in new[] { Environment.SpecialFolder.ProgramFiles, Environment.SpecialFolder.ProgramFilesX86, Environment.SpecialFolder.CommonProgramFiles, Environment.SpecialFolder.CommonProgramFilesX86 })
        {
            var root = Environment.GetFolderPath(folder).TrimEnd('\\');
            if (string.IsNullOrWhiteSpace(root) || !path.StartsWith(root + "\\", StringComparison.OrdinalIgnoreCase)) continue;
            var first = path[(root.Length + 1)..].Split('\\')[0];
            if (first.StartsWith("Microsoft", StringComparison.OrdinalIgnoreCase) || first.StartsWith("Windows", StringComparison.OrdinalIgnoreCase) || first.Equals("ModifiableWindowsApps", StringComparison.OrdinalIgnoreCase)) return true;
        }
        var drive = Path.GetPathRoot(path) ?? "";
        return Within(path, Path.Combine(drive, "WindowsApps")) || Within(path, Path.Combine(drive, "XboxGames"));
    }
    private static HashSet<string> NameKeys(string name)
    {
        var clean = Regex.Replace(name, @"\s*[\(\[]?(?:x64|x86|64-bit|32-bit)[\)\]]?", "", RegexOptions.IgnoreCase);
        clean = Regex.Replace(clean, @"\s+\d+(?:\.\d+)+(?:\s.*)?$", "");
        string[] generic = ["windows", "microsoft", "software", "application", "runtime", "update", "programs", "system", "settings", "classes"];
        return new[] { Compact(name), Compact(clean) }.Where(value => value.Length >= 3 && !generic.Contains(value)).ToHashSet(StringComparer.OrdinalIgnoreCase);
    }
}
