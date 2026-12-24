using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Text.RegularExpressions;
using CommunityToolkit.Mvvm.ComponentModel;
using RooIndustries.Optimizer;

namespace RooIndustries.OptimizationSuite.ViewModels;

public partial class TweakSection : ObservableObject
{
    public string Id { get; }
    public string Name { get; }
    public string Icon => "tweak-" + Id;
    [ObservableProperty] private bool _isSelected;
    [ObservableProperty] private bool _isPointerOver;
    [ObservableProperty]
    [NotifyPropertyChangedFor(nameof(Selection))]
    [NotifyPropertyChangedFor(nameof(SelectionAccessibleName))]
    private int _selectedCount;
    public string Selection => SelectedCount == 0 ? "" : SelectedCount.ToString();
    public string SelectionAccessibleName => SelectedCount + " picked";
    public TweakSection(string id, string name) { Id = id; Name = name; }
    public override string ToString() => Name;
}

public sealed record TweakPresentation(string Section, string? Name = null, string? Description = null, string? Topic = null, Dictionary<string, string>? Choices = null, string? Summary = null, Dictionary<string, JsonElement>? Defaults = null, string? TitleName = null, Dictionary<string, string>? Titles = null, bool Untested = false);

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
    public const string Untested = "Not tested by Roo Industries. Check the value before you apply it.";
    private const string Ownership = "Makes your Windows account the owner of this file or folder and gives it full control. Files and folders inside don't get this access and stay as they are. Rules that deny access still count.";
    public static string Help(TweakDefinition definition)
    {
        if (Entries.Value.TryGetValue(definition.Id, out var entry)) return string.Join(" ", new[] { entry.Description, entry.Untested ? Untested : null }.OfType<string>());
        return definition.Options.Any(option => option.Controls?.Any(control => control.Address.Kind == "file-ownership") == true) ? Ownership : definition.Description;
    }
    public static string Refresh(string refresh) => refresh switch
    {
        "none" => "",
        "restart" or "Restart Windows." or "Restart Windows to activate adapter DNS settings." => "Restart Windows after applying",
        "sign-out" => "Sign out after applying",
        "reopen affected apps" or "Restart apps already open when policy changed." => "Reopen affected apps after applying",
        "explorer-refresh" or "Refresh File Explorer." or "Refresh taskbar." => "Reopen Explorer after applying",
        "new-windows-or-sign-out" => "Reopen affected apps or sign out",
        "Browser restart required." => "Restart your browser after applying",
        "Restart Outlook." => "Reopen Outlook after applying",
        "Restart affected game." => "Restart the game after applying",
        "Use input-settings refresh; verify effective cursor behavior." => "Check how the pointer moves after applying",
        "Notify shell and affected apps; recheck visible result." => "Reopen apps that don't change right away",
        "Adapter capability and provider determine whether reconnection/restart is needed." => "Your network may reconnect, and some adapters need a restart",
        "Sign out or restart Explorer as required by target build." => "Reopen Explorer or sign out after applying",
        "Next applicable crash screen; do not trigger a crash to test." => "Shows on the next crash screen",
        "Next sign-in or sign-out." => "Shows the next time you sign in or out",
        "Restart affected applications; some existing processes may require reboot." => "Reopen affected apps after applying. Some need a Windows restart",
        _ => refresh.StartsWith("Policy supports live refresh", StringComparison.OrdinalIgnoreCase) ? "" : refresh,
    };
    public const string HypervisorId = "windows.f621c6877f2af1d1";
    private static readonly (string Setting, string Option, string Protection)[] Weaker =
    [
        ("windows.a37f2d7904b12d56", "choice-95a6ed84299d0109", "Memory Integrity"),
        ("windows.1d01b65657d5e690", "choice-c4697634bc8964cb", "Memory Integrity"),
        ("windows.ebcb7d7c938e041a", "choice-95a6ed84299d0109", "VBS"),
        ("windows.ae43ec1ad4d18806", "choice-c4697634bc8964cb", "VBS"),
        ("windows.1a312f189b5815d5", "choice-6b253977ea5987f3", "VBS for Hyper-V"),
        ("windows.22bf56124768d4a0", "choice-95a6ed84299d0109", "the VBS hardware requirement"),
        ("windows.3d74ed5a692c3882", "choice-c4697634bc8964cb", "the VBS hardware requirement"),
        ("windows.828d4b1f887bfaad", "choice-95a6ed84299d0109", "Credential Guard"),
        ("windows.ebdd8782dfaaa8f9", "choice-95a6ed84299d0109", "Credential Guard"),
        ("windows.f6deda9293f22576", "choice-95a6ed84299d0109", "Credential Guard"),
        ("windows.fc77ad1ae7fd45fa", "choice-c4697634bc8964cb", "Credential Guard"),
        ("windows.b10f431287eb9ff8", "choice-c4697634bc8964cb", "Credential Guard"),
        ("windows.d47c42ef436fb54a", "choice-95a6ed84299d0109", "Secure Launch"),
        ("windows.bd24cb899aeebe80", "choice-95a6ed84299d0109", "Secure Launch"),
        ("windows.f621c6877f2af1d1", "choice-8a82bd73e2e93338", "the Windows hypervisor"),
        ("windows.0c2df5b4c9887da8", "choice-dc6b5cc8eae3dd25", "Spectre and Meltdown protections"),
        ("windows.6eec44b714e4d017", "choice-8dec51f655aab290", "Control Flow Guard"),
        ("windows.dadbb9f2b31a9392", "choice-95a6ed84299d0109", "graphics memory isolation (IOMMU)"),
        ("windows.dadbb9f2b31a9392", "choice-c4697634bc8964cb", "graphics memory isolation (IOMMU)"),
        ("windows.eebc9f3fde48834c", "choice-5a2b45fa154b0ead", "memory randomization"),
        ("windows.feed5b43081ccd87", "choice-469cfe8a8a4f4b3c", "wider memory randomization for 64-bit programs"),
        ("windows.ff7c1955e9c48cfa", "choice-96716c2fb599b6fc", "crash handler checks"),
        ("windows.209394b3339a463a", "choice-95a6ed84299d0109", "the Vulnerable Driver Blocklist"),
        ("windows.2bed5dfcc012b1f5", "choice-95a6ed84299d0109", "SmartScreen for apps and files"),
        ("windows.8770c13a482bd972", "choice-de47ebe4b6969437", "SmartScreen for apps and files"),
        ("windows.3c421799a5643233", "choice-95a6ed84299d0109", "SmartScreen in Microsoft Edge"),
        ("windows.2c56cc57717e19c9", "choice-95a6ed84299d0109", "SmartScreen in the old Microsoft Edge"),
        ("windows.0e29582612b9ff5d", "choice-95a6ed84299d0109", "SmartScreen in Microsoft Edge"),
        ("windows.3c49771ddf437bdd", "choice-95a6ed84299d0109", "SmartScreen in Microsoft Edge"),
        ("windows.193cbbce6c82b9b6", "choice-95a6ed84299d0109", "website typo protection in Microsoft Edge"),
        ("windows.c64a4368b6d3a0f4", "choice-95a6ed84299d0109", "website typo protection in Microsoft Edge"),
        ("windows.53f9e4a99f6dcaac", "choice-95a6ed84299d0109", "User Account Control"),
        ("windows.03ccdfd10dd6bbc6", "choice-95a6ed84299d0109", "User Account Control prompts for administrators"),
        ("windows.bcf993da8ddf0da3", "choice-95a6ed84299d0109", "the secure screen behind User Account Control prompts"),
        ("windows.6b9cebfef5eca2fa", "choice-6b253977ea5987f3", "Microsoft Defender on older Windows versions"),
        ("windows.bb5569870c963eee", "choice-95a6ed84299d0109", "cloud protection in Microsoft Defender"),
        ("windows.e1226e6265b7dfce", "choice-bc7f049e45c0df77", "Windows Firewall on work networks"),
        ("windows.dbbbac27259f4d9c", "choice-bc7f049e45c0df77", "Windows Firewall on private networks"),
        ("windows.2a7d3beec5a82a37", "choice-bc7f049e45c0df77", "Windows Firewall on public networks"),
        ("windows.11f32cc92c4077e9", "choice-6b253977ea5987f3", "automatic Windows updates"),
        ("windows.aebfce7259b9cf2b", "choice-ee9a883679cdfeb1", "automatic Windows updates"),
        ("windows.2a9bde13ddb649f3", "choice-ee9a883679cdfeb1", "automatic Windows updates"),
        ("windows.f310d2c0307c90b8", "choice-cab442980235b637", "monthly Windows updates until 2033"),
        ("windows.b30781766994f66e", "choice-10bf53c358fa5c3d", "Windows updates until 2033"),
        ("windows.72fcf05d8d3eb1d2", "choice-6b253977ea5987f3", "access to Windows Update"),
        ("windows.65a494abd30751df", "choice-01c43a1bb3484ba2", "the Windows Update service"),
        ("windows.baef2bd52b7956ed", "choice-d077b674552aa05a", "connections to the listed Windows Update addresses"),
        ("windows.ca21070803421d26", "choice-95a6ed84299d0109", "the block on remote connections to this PC"),
        ("windows.5d7add5cbb495d27", "choice-95a6ed84299d0109", "SmartScreen web checks for Microsoft Store apps"),
        ("windows.e9102b9b50352aad", "choice-6b253977ea5987f3", "the first warning about Remote Desktop files"),
        ("windows.f69bc8602fbe13ca", "choice-6b253977ea5987f3", "the newer warnings about Remote Desktop files"),
        ("windows.7d8fcb29bd58e61a", "choice-01c43a1bb3484ba2", "the Update Orchestrator service"),
        ("windows.bdee78b3d81a9425", "choice-ee9a883679cdfeb1", "background downloads for Windows Update (BITS)"),
        ("windows.8522dcf3c460532d", "choice-01c43a1bb3484ba2", "background downloads for Windows Update (BITS)"),
        ("windows.f1edfabad5ece1fa", "choice-01c43a1bb3484ba2", "the scheduled start of Windows Update"),
        ("windows.171a004ed11767da", "choice-abe3c9cd2753a893", "automatic sample sending in Microsoft Defender"),
        ("windows.f869659084b9cfa8", "choice-959723ea7b62f95c", "automatic sample sending in Microsoft Defender"),
        ("windows.adc94ec3386b09e3", "choice-95a6ed84299d0109", "updates for other Microsoft products"),
        ("windows.adc94ec3386b09e3", "choice-c4697634bc8964cb", "updates for other Microsoft products"),
        ("windows.a14cd3ba30a7851b", "choice-959723ea7b62f95c", "automatic installation of Windows updates"),
        ("windows.9ab8a7d6d516ec18", "choice-f7f5bee3238a418e", "new Windows versions until 2033"),
        ("windows.89bbc1696582864f", "choice-959723ea7b62f95c", "automatic updates for Microsoft Store apps"),
        ("windows.c54200c456d6fc40", "choice-69d9dd0087e57584", "encrypted DNS in Microsoft Edge"),
        ("windows.28146ee0c1c01a41", "choice-5d2fc10b38b64fc2", "the check for misused system handles"),
        ("windows.425c7c122debad41", "choice-c40ff98b4b385d37", "the block on old-style add-ins"),
        ("windows.4e370476ec7da1d5", "choice-becc1f1ad15a3fd1", "mandatory memory randomization"),
        ("windows.edfcc4d1ab758ab8", "choice-af6083940d1a7fef", "the block on jumps into shared functions a program never asked for"),
        ("windows.f906140db3b12805", "choice-4da5f609ee854f17", "the block on code created while programs run"),
        ("windows.fb2a5a0a4f1642de", "choice-e36f4c3110949957", "the block on program files from network shares"),
        ("windows.75800f3d9de3671e", "choice-6b253977ea5987f3", "automatic maintenance, which includes malware scans"),
    ];
    private static readonly HashSet<string> OffUntilSet = new(StringComparer.Ordinal)
    {
        "windows.1d01b65657d5e690", "windows.ae43ec1ad4d18806", "windows.fc77ad1ae7fd45fa", "windows.b10f431287eb9ff8", "windows.3d74ed5a692c3882",
        "windows.dadbb9f2b31a9392", "windows.adc94ec3386b09e3", "windows.28146ee0c1c01a41", "windows.425c7c122debad41",
        "windows.4e370476ec7da1d5", "windows.edfcc4d1ab758ab8", "windows.f906140db3b12805", "windows.fb2a5a0a4f1642de",
    };
    public static bool Weakens(string setting, string option) => Weaker.Any(item => item.Setting == setting && item.Option == option);
    public static bool Weakens(TweakDefinition setting, TweakPlan plan) => setting.Options.Where(option => Weakens(setting.Id, option.Id)).Any(option =>
        option.Changes.Any(change => plan.Changes.Any(planned => TweakRead.SameValue(TweakEngine.Desired(change), planned.After) && change.Address.Hive == planned.Before.Address.Hive && change.Address.View == planned.Before.Address.View
            && string.Equals(change.Address.KeyPath, planned.Before.Address.KeyPath, StringComparison.OrdinalIgnoreCase) && string.Equals(change.Address.ValueName, planned.Before.Address.ValueName, StringComparison.OrdinalIgnoreCase)
            && (!OffUntilSet.Contains(setting.Id) || planned.Before.Value?.Bytes.Any(part => part != 0) == true)))
        || (option.Controls ?? []).Any(control => plan.Controls?.Changes.Any(planned =>
        {
            var claim = new ControlClaim(setting.Id, option.Id, planned.Before, control.Value, control.Patch);
            return planned.Before.Address == control.Address && !ControlComposition.Matches(claim, planned.Before.Value) && ControlComposition.Matches(claim, planned.After)
                && (!OffUntilSet.Contains(setting.Id) || control.Value.EnumerateObject().Any(field => planned.Before.Value.TryGetProperty(field.Name, out var before) && before.ValueKind == JsonValueKind.String && before.GetString() == "ON"));
        }) == true));
    public static string[] Protections(IEnumerable<string> settings)
    {
        var names = Weaker.Where(item => settings.Contains(item.Setting)).Select(item => item.Protection).Distinct().ToArray();
        return names.Contains("VBS") ? names.Where(name => name is not ("VBS for Hyper-V" or "the VBS hardware requirement")).ToArray() : names;
    }
    private static readonly HashSet<string> ProperNames = new(StringComparer.Ordinal)
    {
        "Windows", "Microsoft", "Microsoft's", "Edge", "Office", "Cortana", "Copilot", "Bing", "Adobe", "Defender", "Recall", "Xbox", "Bluetooth", "Outlook", "Spectre",
        "Cloudflare", "Google", "Logitech", "Mullvad", "Quad9", "Razer", "Cocreator", "Hyper-V",
    };
    private static string InSentence(string name)
    {
        var words = name.Split(' ', 3);
        var keep = ProperNames.Contains(words[0]) || words[0].Skip(1).Any(char.IsUpper) || words.Length > 1 && words[1] is [var first, var second, ..] && char.IsUpper(first) && char.IsLower(second);
        return keep || name.Length == 0 ? name : char.ToLowerInvariant(name[0]) + name[1..];
    }
    public const string DefaultProfileId = "my-settings";
    public const string DefaultProfileName = "Windows settings";
    public const string RestorePointLimit = "Restore point time limit";
    public static string[]? ProfileIds(TweakChoiceFile? choices, TweakRecovery? recovery) => choices is null || recovery is null ? null
        : [.. choices.Profiles.Select(profile => profile.Id), .. (recovery.State?.Profiles ?? []).Select(profile => profile.Id), .. (recovery.State?.History ?? []).Select(entry => entry.ProfileId)];
    private static bool NamesDefault(string[]? ids) => ids?.Contains(DefaultProfileName) == false;
    public static string ProfileName(string id, string[]? ids, IEnumerable<TweakControlRead>? targets = null)
    {
        if (OwnedPaths(targets).FirstOrDefault() is { } file) return "File ownership: " + Path.GetFileName(file);
        if (id.StartsWith("file-permissions-", StringComparison.Ordinal)) return "File ownership";
        if (id.StartsWith("restore-point-", StringComparison.Ordinal)) return RestorePointLimit;
        return id == DefaultProfileId && NamesDefault(ids) ? DefaultProfileName : id;
    }
    public static string[] OwnedPaths(IEnumerable<TweakControlRead>? targets) => (targets ?? []).Where(target => target.Address.Kind == "file-ownership")
        .Select(target => target.Address.Target.StartsWith("selected:", StringComparison.Ordinal) ? target.Address.Target[9..] : target.Address.Target).Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
    public static string[] OwnedPaths(TweakState? state) => OwnedPaths((state?.Profiles ?? []).SelectMany(profile => profile.Controls ?? []).Select(claim => claim.Target)
        .Concat((state?.History ?? []).SelectMany(entry => entry.Controls ?? []).Select(change => change.Before)));
    public static string Folder(string path, string[] others)
    {
        var parts = path.Split('\\', '/');
        var folders = parts[..^1];
        var twins = others.Where(other => !string.Equals(other, path, StringComparison.OrdinalIgnoreCase)).Select(other => other.Split('\\', '/'))
            .Where(other => string.Equals(other[^1], parts[^1], StringComparison.OrdinalIgnoreCase)).Select(other => other[..^1]).ToArray();
        var count = 1;
        while (count < folders.Length && twins.Any(twin => twin.TakeLast(count).SequenceEqual(folders.TakeLast(count), StringComparer.OrdinalIgnoreCase))) count++;
        return count < folders.Length ? "…\\" + string.Join('\\', folders[^count..]) : string.Join('\\', folders) + (count == 1 ? "\\" : "");
    }
    public static string ProfileId(string name, string[]? ids) => name.Trim() == DefaultProfileName && NamesDefault(ids) ? DefaultProfileId : name;
    public static string PlainChoice(string choice) => Regex.Replace(choice, @" \(\d+\)$", "");
    public static string Title(TweakPresentation presentation, string name, TweakChoice choice, bool reset)
    {
        if (presentation.Titles?.GetValueOrDefault(choice.Id) is { } title) return title;
        var subject = presentation.TitleName ?? InSentence(name);
        if (reset) return "Use Windows' default for " + subject;
        return PlainChoice(choice.Name) switch
        {
            "On" or "Enabled" => "Turn on " + subject,
            "Off" or "Disabled" => "Turn off " + subject,
            "Block" or "Blocked" or "Block all apps" or "Deny" or "Force Deny" => "Block " + subject,
            "Allow" or "Allowed" => "Allow " + subject,
            "Hide" or "Hidden" => "Hide " + subject,
            "Show" or "Shown" => "Show " + subject,
            "Stopped" => "Stop " + subject + " now",
            "Running" => "Start " + subject + " now",
            "Manual" => "Start " + subject + " only when needed",
            "Automatic" => "Start " + subject + " automatically",
            var other when other.StartsWith("System start", StringComparison.Ordinal) => "Start " + subject + " with Windows",
            var other => "Set " + subject + " to " + other,
        };
    }
}
