using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Reflection;
using System.Security.AccessControl;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using RooIndustries.Optimizer;

namespace RooIndustries.OptimizationSuite.Services;

public sealed record PendingUpdate([property: JsonRequired] string FromVersion, [property: JsonRequired] string ToVersion,
    [property: JsonRequired] DateTime StartedAtUtc, [property: JsonRequired] string LogPath);

public sealed class UpdateService
{
    private string DownloadRetry => AutomaticDownloads && !State.Installing ? "The app will try again later." : "Select Download update in Settings to try again.";
    private string Mismatch => "The download didn't match the signed release, so it was deleted. " + DownloadRetry;
    private readonly Uri? _feed;
    private readonly HttpClient _http = new(new HttpClientHandler { AllowAutoRedirect = false, UseCookies = false }) { Timeout = Timeout.InfiniteTimeSpan };
    private readonly SettingsStore _settings;
    private readonly SemaphoreSlim _gate = new(1, 1);
    private readonly CancellationTokenSource _stop = new();
    private readonly InstallGate _install = new(() => App.Operations.RecoverAndReadGameSessionsAsync(), () => App.Live.GetGameTuneSessionStatusResultAsync(), InstallGate.TimerOn, InstallDrive);
    private DispatcherQueue? _dispatcher;
    private PolicyRootLease? _storageLease;
    private string? _root;
    private UpdateRelease? _release;
    private byte[]? _envelope;
    private FileStream? _installerHandle;
    private bool _started;
    private bool _later;
    private bool _handoff;
    private bool _waiting;
    private bool _incomplete;
    public event Action? Changed;
    public UpdateState State { get; private set; }
#if ROO_INDUSTRIES_TEST_HOOKS
    public bool Enabled => _feed is not null || _fixture;
#else
    public bool Enabled => _feed is not null;
#endif
    public static string CurrentVersion => typeof(App).Assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion ?? "";

    public UpdateService(SettingsStore settings)
    {
        _settings = settings;
        using var stream = typeof(App).Assembly.GetManifestResourceStream("RooIndustries.UpdateFeed");
        using var reader = stream is null ? null : new StreamReader(stream);
        var line = reader?.ReadToEnd().TrimStart('\uFEFF').Trim();
        var url = line is not null && line.StartsWith("url=", StringComparison.Ordinal) ? line[4..].Trim() : "";
        if (Uri.TryCreate(url, UriKind.Absolute, out var feed) && feed.Scheme == Uri.UriSchemeHttps) _feed = feed;
        State = new(url.Length == 0 ? "This build doesn't check for updates." : _feed is null ? "Couldn't check for updates because this build's update address is invalid." : "Updates are checked automatically.");
    }

    public bool AutomaticDownloads
    {
        get => _settings.IsReady && _settings.Get("downloadUpdatesAutomatically") != "0";
        set
        {
            if (_settings.Set("downloadUpdatesAutomatically", value ? "1" : "0") is { } error)
            {
                Status("Couldn't save this setting: " + error);
                return;
            }
            RefreshAutomaticDownloads();
        }
    }

    internal void RefreshAutomaticDownloads()
    {
        Notify();
        if (AutomaticDownloads && State.CanDownload) _ = DownloadAsync();
    }

    public bool ShowBanner => !_later && State.Banner.Length > 0;
    public void Later() { _later = true; Notify(); }
    public void Stop() => _stop.Cancel();

    private void Notify() => _dispatcher?.TryEnqueue(() => Changed?.Invoke());
    private void Set(UpdateState state)
    {
        if (_incomplete) state = state with { Banner = State.Banner, BannerKind = State.BannerKind };
        if (state.Status != State.Status) state = state with { Refused = false };
        State = _waiting && state.Ready && !state.Busy && RunningChanges.Any ? state with { Status = InstallGate.ChangeRunning, Refused = true } : state;
        Notify();
    }
    private void Status(string text) { Set(State with { Status = text }); AppLog.Write("update", text); }
    private void Refuse(string text) { _waiting = text == InstallGate.ChangeRunning; State = State with { Status = text, Refused = true }; Notify(); AppLog.Write("update", text); }
    private static string Describe(UpdateFeedResult r) => r.Kind + (r.KeyId is { } key ? ", key " + key : "") + (r.Release is { } release ? ", release " + release.Version : "") + ". " + r.Reason;
    private void LogFeed(string outcome, string source = "Feed") => AppLog.Write("update", source + " " + _feed!.IdnHost + ": " + outcome.TrimEnd('.') + "; installed " + CurrentVersion + ".");

    public void Start(DispatcherQueue dispatcher)
    {
        if (_started) return;
        _started = true;
        _dispatcher = dispatcher;
        RunningChanges.Finished += () => dispatcher.TryEnqueue(ChangeFinished);
#if ROO_INDUSTRIES_TEST_HOOKS
        if (BrandCompatibility.EnvironmentValue("ROO_INDUSTRIES_TEST_UPDATE_READY") is { Length: > 0 } fixture) { Fixture(fixture); return; }
#endif
        _ = ScheduleAsync();
    }

#if ROO_INDUSTRIES_TEST_HOOKS
    private bool _fixture;
    private void Fixture(string version)
    {
        _fixture = true;
        _release = new UpdateRelease(version, DateTimeOffset.UtcNow, new Uri("https://fixture.invalid/setup.exe"), 1, new string('0', 64), "Fixture release notes.");
        Set(State with { Ready = true, Notes = _release.Notes, Status = "Version " + version + " is ready to install", Banner = "Version " + version + " is ready to install", BannerKind = "ready" });
    }
#endif

    private void ChangeFinished()
    {
        if (RunningChanges.Any) return;
        _waiting = false;
        if (State.Waiting) Set(State with { Status = State.Banner, Refused = false });
    }

    private async Task ScheduleAsync()
    {
        try
        {
            await _gate.WaitAsync(_stop.Token);
            try { await RecoverAsync(); }
            finally { _gate.Release(); }
            if (!Enabled) return;
            await Task.Delay(TimeSpan.FromSeconds(20), _stop.Token);
            while (!_stop.IsCancellationRequested)
            {
                await CheckAsync();
                await Task.Delay(TimeSpan.FromHours(6), _stop.Token);
            }
        }
        catch (OperationCanceledException) { }
        catch (Exception error) { Status("Couldn't check for updates. " + error.Message); }
    }

    private string Storage()
    {
        if (!PolicyRootSecurity.Elevated()) throw new UnauthorizedAccessException("Open the app as an administrator to download and install updates.");
        var data = DataFolder.Require();
        if (!DataFolder.Secured(data)) throw new UnauthorizedAccessException("The app's update data folder is not protected.");
        _root ??= Path.Combine(data, "updates");
        if (!Directory.Exists(_root))
        {
            var security = new DirectoryInfo(data).GetAccessControl();
            security.SetAccessRuleProtection(true, true);
            new DirectoryInfo(_root).Create(security);
        }
        _storageLease ??= PolicyRootLease.Acquire(_root, DataFolder.Kind, deep: true);
        PolicyRootSecurity.RequireSecured(_root, DataFolder.Kind, deep: true);
        if (_storageLease.Moved) throw new UnauthorizedAccessException("The update folder moved while it was being used.");
        return _root;
    }

    private string Folder(UpdateRelease release) => Path.Combine(Storage(), release.Version);
    private string Installer(UpdateRelease release) => Path.Combine(Folder(release), "RooIndustries-OptimizationSuite-" + release.Version + "-setup.exe");
    private string InstallLog(string version) => Path.Combine(Storage(), "install-" + version + ".log");

    private void KeepVersion(string version)
    {
        var root = Storage();
        foreach (var folder in Directory.EnumerateDirectories(root))
            if (Path.GetFileName(folder) != version && SemanticVersion.TryParse(Path.GetFileName(folder), out _)) Directory.Delete(folder, true);
    }

    private async Task CleanInstalledCacheAsync(string root)
    {
        try
        {
            if (!SemanticVersion.TryParse(CurrentVersion, out var installed)) return;
            for (var attempt = 1; ; attempt++)
            {
                var blocked = 0;
                foreach (var folder in Directory.EnumerateDirectories(root))
                {
                    if (!SemanticVersion.TryParse(Path.GetFileName(folder), out var version) || version!.CompareTo(installed) > 0) continue;
                    try { Directory.Delete(folder, true); }
                    catch (Exception error) when (error is IOException or UnauthorizedAccessException)
                    {
                        blocked++;
                        if (attempt == 30) AppLog.Write("update", "Couldn't clean up the installed update: " + error.Message);
                    }
                }
                if (blocked == 0 || attempt == 30) return;
                try { await Task.Delay(1000, _stop.Token); } catch (OperationCanceledException) { return; }
            }
        }
        catch (Exception error) { AppLog.Write("update", "Couldn't clean up the installed update: " + error.Message); }
    }

    private PendingUpdate? ReadPending(string path)
    {
        try
        {
            var pending = OperationFiles.ReadIfPresent<PendingUpdate>(path);
            if (pending is not null && (!SemanticVersion.TryParse(pending.FromVersion, out _) || !SemanticVersion.TryParse(pending.ToVersion, out _) ||
                !string.Equals(pending.LogPath, InstallLog(pending.ToVersion), StringComparison.OrdinalIgnoreCase)))
                throw new InvalidDataException("The versions or the setup log path are not valid.");
            return pending;
        }
        catch (Exception error) when (error is JsonException or InvalidDataException or InvalidOperationException)
        {
            var archive = path + ".invalid-" + DateTime.UtcNow.ToString("yyyyMMddTHHmmssfffffffZ") + "-" + Guid.NewGuid().ToString("N");
            OperationFiles.Retire(path, archive);
            var message = "Couldn't tell if the last update finished because its record was damaged. You have version " + CurrentVersion + ".";
            Set(State with { Status = message, Banner = message, BannerKind = "failed" });
            AppLog.Write("update", message);
            AppLog.Write("update", "Kept the damaged update record at " + archive + ": " + error.Message);
            return null;
        }
    }

    private async Task RecoverAsync()
    {
        try
        {
            if (!PolicyRootSecurity.Elevated()) return;
            var root = Storage();
            var pendingPath = Path.Combine(root, "pending-install.json");
            var pending = ReadPending(pendingPath);
            var incomplete = File.Exists(Path.Combine(AppContext.BaseDirectory, "..", "previous", "ready"));
            if (pending is not null)
            {
                var success = CurrentVersion == pending.ToVersion && !incomplete;
                var message = success ? "Updated to version " + CurrentVersion : "The update to " + pending.ToVersion + " didn't finish" +
                    (incomplete ? ", so the app may be incomplete. Run setup again" : "") + ". Setup log: " + pending.LogPath;
                Set(State with { Status = message, Banner = message, BannerKind = success ? "updated" : "failed" });
                AppLog.Write("update", message);
                OperationFiles.Retire(pendingPath);
                if (success)
                {
                    try
                    {
                        foreach (var log in Directory.EnumerateFiles(root, "install-*.log").Select(path => new FileInfo(path))
                            .OrderByDescending(file => file.LastWriteTimeUtc).ThenByDescending(file => file.Name, StringComparer.Ordinal).Skip(3))
                            log.Delete();
                    }
                    catch (Exception error) { AppLog.Write("update", "Couldn't clean up the installed update: " + error.Message); }
                }
            }
            else if (incomplete)
            {
                const string message = "The last setup didn't finish, so the app may be incomplete. Run setup again.";
                Set(State with { Status = message, Banner = message, BannerKind = "failed" });
                AppLog.Write("update", message);
            }
            _incomplete = incomplete;
            if (!incomplete) _ = CleanInstalledCacheAsync(root);
            if (_feed is null) return;
            if (!SemanticVersion.TryParse(CurrentVersion, out var installedVersion)) return;
            var candidates = Directory.EnumerateDirectories(root).Select(folder => new { Folder = folder, Name = Path.GetFileName(folder) })
                .Where(item => SemanticVersion.TryParse(item.Name, out var version) && version!.CompareTo(installedVersion) > 0).OrderByDescending(item => { SemanticVersion.TryParse(item.Name, out var value); return value; });
            foreach (var candidate in candidates)
            {
                var path = Path.Combine(candidate.Folder, "manifest.json");
                if (!File.Exists(path) || new FileInfo(path).Length > UpdateFeed.MaximumBodyBytes) continue;
                var bytes = OperationFiles.ReadAllBytes(path);
                var result = UpdateFeed.Verify(bytes, 200, _feed, CurrentVersion);
                LogFeed(Describe(result), "Cached feed");
                if (result.Kind != UpdateFeedKind.Available || result.Release is not { } release || release.Version != candidate.Name) continue;
                var installer = Installer(release);
                if (!File.Exists(installer)) continue;
                UpdateFileResult verified;
                using (var input = new FileStream(installer, FileMode.Open, FileAccess.Read, FileShare.Read, 128 * 1024, FileOptions.Asynchronous))
                    verified = await Task.Run(() => UpdateFeed.VerifyInstallerAsync(input, release, _stop.Token));
                if (!verified.Verified)
                {
                    if (verified.Failure == UpdateFileFailure.Canceled) _stop.Token.ThrowIfCancellationRequested();
                    if (verified.Failure == UpdateFileFailure.Mismatch) File.Delete(installer);
                    AppLog.Write("update", verified.Reason);
                    continue;
                }
                _release = release; _envelope = bytes;
                var failed = incomplete || State.BannerKind == "failed" && (pending is null || pending.ToVersion == release.Version);
                Set(State with { Ready = true, Notes = release.Notes, Status = failed ? State.Status : "Version " + release.Version + " is ready to install",
                    Banner = failed ? State.Banner : "Version " + release.Version + " is ready to install", BannerKind = failed ? "failed" : "ready" });
                KeepVersion(release.Version);
                break;
            }
        }
        catch (OperationCanceledException) { }
        catch (Exception error) { Status("Couldn't recover the update. " + error.Message); }
    }

    public async Task CheckAsync()
    {
        if (!Enabled || !await _gate.WaitAsync(0)) return;
        try
        {
            Set(State with { Busy = true, Status = "Checking for updates..." });
#if ROO_INDUSTRIES_TEST_HOOKS
            if (_fixture) { await Task.Delay(1000); Found(_release!, [], ""); return; }
#endif
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(_stop.Token);
            deadline.CancelAfter(TimeSpan.FromSeconds(20));
            var builder = new UriBuilder(_feed!);
            builder.Query = (builder.Query.Length > 1 ? builder.Query[1..] + "&" : "") + "t=" + DateTimeOffset.UtcNow.ToUnixTimeSeconds();
            using var response = await GetAsync(builder.Uri, deadline.Token);
            if (response.StatusCode != HttpStatusCode.OK)
            {
                LogFeed("HTTP " + (int)response.StatusCode);
                Status("Couldn't check for updates (server error " + (int)response.StatusCode + "). Try again later.");
                return;
            }
            if (response.Content.Headers.ContentLength > UpdateFeed.MaximumBodyBytes) throw new InvalidDataException("The update file is too large to read. Try again later.");
            using var input = await response.Content.ReadAsStreamAsync(deadline.Token);
            using var output = new MemoryStream();
            var buffer = new byte[8192];
            while (output.Length <= UpdateFeed.MaximumBodyBytes)
            {
                var read = await input.ReadAsync(buffer.AsMemory(0, (int)Math.Min(buffer.Length, UpdateFeed.MaximumBodyBytes + 1 - output.Length)), deadline.Token);
                if (read == 0) break;
                await output.WriteAsync(buffer.AsMemory(0, read), deadline.Token);
            }
            var bytes = output.ToArray();
            var result = UpdateFeed.Verify(bytes, (int)response.StatusCode, _feed!, CurrentVersion);
            LogFeed(Describe(result));
            if (result.Kind == UpdateFeedKind.Refused) { Status("Couldn't verify the update. " + result.Reason); return; }
            if (result.Kind == UpdateFeedKind.Current)
            {
                _release = null; _envelope = null;
                Set(State with { Ready = false, CanDownload = false, Notes = "", Status = result.Reason, Banner = State.BannerKind == "ready" ? "" : State.Banner });
                return;
            }
            if (!Found(result.Release!, bytes, result.Reason) && AutomaticDownloads) await DownloadCoreAsync();
        }
        catch (OperationCanceledException) { if (_stop.IsCancellationRequested) LogFeed("canceled: the app is closing"); else { LogFeed("failed: The request timed out."); Status("Couldn't check for updates because the connection timed out. Check your internet and try again."); } }
        catch (Exception error) { LogFeed("failed: " + error.Message); Status("Couldn't check for updates. " + error.Message); }
        finally { Set(State with { Busy = false }); _gate.Release(); }
    }

    private bool Found(UpdateRelease release, byte[] envelope, string reason)
    {
        var same = _release == release && State.Ready;
        _release = release; _envelope = envelope;
        Set(State with { Ready = same, CanDownload = !same, Notes = release.Notes, Status = same ? State.BannerKind == "failed" ? State.Banner : "Version " + release.Version + " is ready to install" : reason,
            Banner = same ? State.Banner : "", BannerKind = same ? State.BannerKind : "" });
        return same;
    }

    private async Task<HttpResponseMessage> GetAsync(Uri uri, CancellationToken cancellation)
    {
        for (var redirects = 0; redirects <= 10; redirects++)
        {
            if (uri.Scheme != Uri.UriSchemeHttps) throw new InvalidDataException("The update download wasn't secure, so it was blocked. Try again later.");
            using var request = new HttpRequestMessage(HttpMethod.Get, uri);
            request.Headers.CacheControl = new CacheControlHeaderValue { NoCache = true };
            var response = await _http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, cancellation);
            if ((int)response.StatusCode is not (301 or 302 or 303 or 307 or 308)) return response;
            var location = response.Headers.Location;
            response.Dispose();
            if (location is null) throw new InvalidDataException("Couldn't follow the update link. Try again later.");
            uri = location.IsAbsoluteUri ? location : new Uri(uri, location);
        }
        throw new InvalidDataException("Couldn't reach the update download. Try again later.");
    }

    private void DownloadFailed(string reason)
    {
        var message = "Couldn't download the update: " + reason.TrimEnd('.') + ". " + DownloadRetry;
        Set(State with { Ready = false, CanDownload = true, Status = message, Banner = "", BannerKind = "" });
        AppLog.Write("update", message);
    }

    private void DownloadAgain(string status, string reason)
    {
        Set(State with { Ready = false, CanDownload = true, Status = status, Banner = State.Installing ? status : "", BannerKind = State.Installing ? "failed" : "" });
        AppLog.Write("update", status + " " + reason);
    }

    public async Task DownloadAsync()
    {
        if (!State.CanDownload || !await _gate.WaitAsync(0)) return;
        try { Set(State with { Busy = true }); await DownloadCoreAsync(); }
        catch (OperationCanceledException) { if (!_stop.IsCancellationRequested) DownloadFailed("The download timed out"); }
        catch (Exception error) { DownloadFailed(error.Message); }
        finally { Set(State with { Busy = false }); _gate.Release(); }
    }

    private async Task DownloadCoreAsync()
    {
        if (_release is not { } release || _envelope is null) return;
        string? partial = null;
        try
        {
            var folder = Folder(release);
            Directory.CreateDirectory(folder);
            KeepVersion(release.Version);
            using (var document = JsonDocument.Parse(_envelope)) OperationFiles.Write(Path.Combine(folder, "manifest.json"), document.RootElement);
            var installer = Installer(release);
            partial = installer + ".partial";
            Status("Downloading version " + release.Version + "...");
            File.Delete(partial);
            using var limit = CancellationTokenSource.CreateLinkedTokenSource(_stop.Token);
            limit.CancelAfter(TimeSpan.FromHours(3));
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(limit.Token);
            void RestartStallLimit() => deadline.CancelAfter(TimeSpan.FromSeconds(60));
            RestartStallLimit();
            using var response = await GetAsync(release.InstallerUrl, deadline.Token);
            if (response.StatusCode != HttpStatusCode.OK) throw new IOException("The update server returned error " + (int)response.StatusCode + ".");
            using var input = await response.Content.ReadAsStreamAsync(deadline.Token);
            UpdateFileResult result;
            using (var output = new FileStream(partial, FileMode.CreateNew, FileAccess.Write, FileShare.None, 128 * 1024, FileOptions.Asynchronous))
            {
                result = await Task.Run(() => UpdateFeed.VerifyInstallerAsync(input, release, deadline.Token, output, RestartStallLimit));
                if (result.Verified)
                {
                    await output.FlushAsync(deadline.Token);
                    output.Flush(true);
                }
            }
            if (!result.Verified)
            {
                File.Delete(partial);
                if (result.Failure == UpdateFileFailure.Mismatch) DownloadAgain(Mismatch, result.Reason);
                else if (result.Failure != UpdateFileFailure.Canceled || !_stop.IsCancellationRequested)
                    DownloadFailed(result.Failure == UpdateFileFailure.Canceled ? "The download timed out" : result.Reason);
                return;
            }
            File.Move(partial, installer, overwrite: true);
            Set(State with { Ready = true, CanDownload = false, Status = "Version " + release.Version + " is ready to install", Banner = "Version " + release.Version + " is ready to install", BannerKind = "ready" });
            AppLog.Write("update", State.Status);
        }
        catch (OperationCanceledException) { if (!_stop.IsCancellationRequested) DownloadFailed("The download timed out"); }
        catch (Exception error) { DownloadFailed(error.Message); }
        finally
        {
            if (partial is not null)
            {
                try { File.Delete(partial); }
                catch (Exception error) { AppLog.Write("update", "Couldn't remove the partial download: " + error.Message); }
            }
        }
    }

    private static (string Drive, long Free) InstallDrive()
    {
        var drive = new DriveInfo(Path.GetPathRoot(AppContext.BaseDirectory)!);
#if ROO_INDUSTRIES_TEST_HOOKS
        if (long.TryParse(BrandCompatibility.EnvironmentValue("ROO_INDUSTRIES_TEST_INSTALL_FREE_BYTES"), out var free)) return (drive.Name, free);
#endif
        return (drive.Name, drive.AvailableFreeSpace);
    }

    public async Task InstallAsync(XamlRoot xamlRoot)
    {
        if (!State.CanInstall || _release is not { } release || !await _gate.WaitAsync(0)) return;
        IDisposable? hold = null;
        try
        {
            Set(State with { Busy = true, Installing = true, Refused = false });
            if (await _install.ReasonAsync() is { } reason) { Refuse(reason); return; }
            var dialog = new ContentDialog { XamlRoot = xamlRoot, Title = "Install version " + release.Version + " now?",
                Content = "The app closes, installs the update and opens again. It takes about a minute. Your settings, saved rules and undo information are kept.",
                PrimaryButtonText = "Install update", CloseButtonText = "Not now", DefaultButton = ContentDialogButton.Close };
            if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
#if ROO_INDUSTRIES_TEST_HOOKS
            if (_fixture) { Status("Fixture release: setup isn't started."); return; }
#endif
            var installer = Installer(release);
            if (!File.Exists(installer)) { DownloadAgain("The downloaded update is no longer on this PC. " + DownloadRetry, installer); return; }
            _installerHandle = new FileStream(installer, FileMode.Open, FileAccess.Read, FileShare.Read, 128 * 1024, FileOptions.Asynchronous);
            var verification = await Task.Run(() => UpdateFeed.VerifyInstallerAsync(_installerHandle, release, _stop.Token));
            if (!verification.Verified && verification.Failure != UpdateFileFailure.Mismatch) throw new InvalidDataException(verification.Reason);
            if (!verification.Verified || FileVersionInfo.GetVersionInfo(installer).ProductVersion?.TrimEnd(' ') != release.Version)
            {
                _installerHandle.Dispose();
                File.Delete(installer);
                DownloadAgain(Mismatch, verification.Verified ? "The installer has a different version than the signed release." : verification.Reason);
                return;
            }
            var root = Storage();
            var log = InstallLog(release.Version);
            if (await _install.ReasonAsync() is { } finalReason) { Refuse(finalReason); return; }
            if ((hold = RunningChanges.TryHold()) is null) { Refuse(InstallGate.ChangeRunning); return; }
            OperationFiles.Write(Path.Combine(root, "pending-install.json"), new PendingUpdate(CurrentVersion, release.Version, DateTime.UtcNow, log));
            var start = new ProcessStartInfo(installer) { UseShellExecute = false, WorkingDirectory = Folder(release),
                Arguments = "/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /CLOSEAPPLICATIONS /LOG=\"" + log + "\" /ROORELAUNCH=1 /ROOWAITPID=" + Environment.ProcessId };
            RuntimeEnvironment.Apply(start);
            using var setup = await Task.Run(() => Process.Start(start)) ?? throw new InvalidOperationException("Windows did not start the update installer.");
            _handoff = true;
            AppLog.Write("update", "Started installer PID " + setup.Id + " for " + release.Version + ". Setup log: " + log);
            Stop();
            App.MainWindow?.Close();
            App.Quit();
        }
        catch (Exception error)
        {
            Refuse("Couldn't install the update. " + error.Message);
            if (!_handoff && _root is not null)
            {
                try { OperationFiles.Retire(Path.Combine(_root, "pending-install.json")); }
                catch (Exception cleanup) when (cleanup is IOException or UnauthorizedAccessException) { AppLog.Write("update", "The pending update record could not be removed: " + cleanup.Message); }
            }
        }
        finally
        {
            if (!_handoff) { hold?.Dispose(); _installerHandle?.Dispose(); _installerHandle = null; Set(State with { Busy = false, Installing = false }); }
            _gate.Release();
        }
    }
}
