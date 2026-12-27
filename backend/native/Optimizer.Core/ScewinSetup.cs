#nullable enable
using System.ComponentModel;
using System.Diagnostics;
using System.Net.Http;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;

namespace RooIndustries.Optimizer;

public sealed class ScewinSetup
{
    internal const string Unusable = "The app couldn't get SCEWIN from MSI's download. If you have SCEWIN, "
        + "open \"Use your own SCEWIN folder\" and select \"Pick package folder\".";
    internal const string Interrupted = "The SCEWIN download didn't finish. Check your internet connection and try again.";
    private const string Downloading = "Downloading SCEWIN package";
    private static readonly HttpClient Client = new(new SocketsHttpHandler { AllowAutoRedirect = false });
    private static readonly Uri Package = new("https://download.msi.com/uti_exe/desktop/MSI-Center.zip");
    private static readonly ScewinFile[] Files =
    [
        new("SCEWIN_64.exe", 684912, "2D78E7BB62FCAB44C54FE853F51E8836ADA45EA374027423BCB6D7A5DB46502B", "CN=AMI US HOLDINGS INC"),
        new("amifldrv64.sys", 29056, "E7CBFB16261DE1C7F009431D374D90E9EB049BA78246E38BC4C8B9E06F324B6F", "CN=\"American Megatrends, Inc.\""),
        new("amigendrv64.sys", 35200, "FFC72F0BDE21BA20AA97BEE99D9E96870E5AA40CCE9884E44C612757F939494F", "CN=\"American Megatrends, Inc.\"")
    ];
    private readonly HttpClient _client;
    private readonly ScewinFile[] _files;
    private readonly long _maximumDownload;
    private readonly Func<string, long> _freeSpace;

    public ScewinSetup() : this(Client, Files, ScewinPackage.MaximumFile) { }
    internal ScewinSetup(HttpClient client, ScewinFile[] files, long maximumDownload, Func<string, long>? freeSpace = null)
    {
        _client = client; _files = files; _maximumDownload = maximumDownload;
        _freeSpace = freeSpace ?? (drive => new DriveInfo(drive).AvailableFreeSpace);
    }

    public async Task<string> InstallAsync(string packagesRoot, IProgress<string>? progress = null, CancellationToken cancellation = default)
    {
        if (!OperatingSystem.IsWindows() || RuntimeInformation.OSArchitecture != Architecture.X64)
            throw new PlatformNotSupportedException("Automatic SCEWIN setup requires Windows on an x64 PC.");
        packagesRoot = Path.GetFullPath(packagesRoot);
        using var operation = OperationFiles.Lock(Path.Combine(packagesRoot, "setup"));
        RemoveLeftovers(packagesRoot);
        var staging = Path.Combine(packagesRoot, ".setup-" + Guid.NewGuid().ToString("N"));
#if GOVERNOR_TEST_HOOKS
        TestStorage.Data(staging);
#endif
        Directory.CreateDirectory(staging);
        try
        {
            var extracted = Directory.CreateDirectory(Path.Combine(staging, "package")).FullName;
            await DownloadAsync(Package, Path.Combine(staging, "sdk.exe"), extracted, progress, cancellation).ConfigureAwait(false);
            var package = await Task.Run(() =>
            {
                progress?.Report("Verifying SCEWIN and driver signatures…");
                return ScewinProvider.Inspect(extracted, _files);
            }, cancellation).ConfigureAwait(false);
            var destination = ScewinProvider.SetUp(extracted, package, packagesRoot);
            try
            {
                OperationFiles.Write(Path.Combine(destination, "source.json"), new { url = Package, acquiredAt = DateTimeOffset.UtcNow });
                cancellation.ThrowIfCancellationRequested();
                return destination;
            }
            catch { Directory.Delete(destination, true); throw; }
        }
        catch (IOException error) when (error.HResult is unchecked((int)0x80070070) or unchecked((int)0x80070027))
        {
            throw new IOException("Drive " + Drive(staging) + " ran out of space. Free up some space and try again.", error);
        }
        finally { Directory.Delete(staging, true); }
    }

    private static string Drive(string path) => Path.GetPathRoot(path)!.TrimEnd('\\');

    private static void RemoveLeftovers(string packagesRoot)
    {
        foreach (var folder in new DirectoryInfo(packagesRoot).GetDirectories(".setup-*"))
        {
            if (!Regex.IsMatch(folder.Name, "^[.]setup-[0-9a-f]{32}$") || folder.Attributes.HasFlag(FileAttributes.ReparsePoint)) continue;
            try { FileLease.DeleteTree(folder.FullName); }
            catch (Exception error) when (error is IOException or InvalidDataException or UnauthorizedAccessException or Win32Exception) { }
        }
    }

    internal async Task DownloadAsync(Uri uri, string installer, string destination, IProgress<string>? progress, CancellationToken cancellation)
    {
        progress?.Report(Downloading + "…");
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        try
        {
            using var response = await GetAsync(uri, cancellation);
            var expected = response.Content.Headers.ContentLength;
            if (!response.IsSuccessStatusCode || expected > _maximumDownload) throw new InvalidDataException(Unusable);
            var needed = expected ?? _maximumDownload;
            if (needed > _freeSpace(Path.GetPathRoot(installer)!))
                throw new IOException($"Free at least {Math.Ceiling(needed / 107374182.4) / 10} GB on drive {Drive(installer)} and try again.");
            await using var input = await response.Content.ReadAsStreamAsync(cancellation);
            using var download = new DownloadStream(input, expected, _maximumDownload, deadline, progress);
            if (await Task.Run(() => ScewinPackage.Extract(download, installer, needed, _files, destination, deadline.Token), deadline.Token)) return;
        }
        catch (Exception error) when (error is OperationCanceledException or HttpRequestException)
        {
            cancellation.ThrowIfCancellationRequested();
            if (error is OperationCanceledException && deadline.IsCancellationRequested) throw new InvalidDataException(Unusable, error);
            throw new IOException(Interrupted, error);
        }
        catch (InvalidDataException error) { throw new InvalidDataException(Unusable, error); }
        throw new InvalidDataException(Unusable);
    }

    private async Task<HttpResponseMessage> GetAsync(Uri uri, CancellationToken cancellation)
    {
        for (var redirects = 0; redirects <= 5; redirects++)
        {
            var host = uri.IdnHost;
            if (uri.Scheme != "https" || !uri.IsDefaultPort
                || !host.Equals("msi.com", StringComparison.OrdinalIgnoreCase) && !host.EndsWith(".msi.com", StringComparison.OrdinalIgnoreCase)) break;
            var response = await _client.GetAsync(uri, HttpCompletionOption.ResponseHeadersRead, cancellation);
            if ((int)response.StatusCode is not (301 or 302 or 303 or 307 or 308) || response.Headers.Location is not { } next) return response;
            response.Dispose();
            uri = new Uri(uri, next);
        }
        throw new InvalidDataException(Unusable);
    }

    private sealed class DownloadStream(Stream input, long? expected, long maximum, CancellationTokenSource deadline, IProgress<string>? progress) : ForwardStream
    {
        private readonly byte[] _buffer = new byte[131072];
        private readonly Stopwatch _reported = Stopwatch.StartNew();
        private long _received;

        public override int Read(Span<byte> destination)
        {
            int read;
            deadline.CancelAfter(TimeSpan.FromMinutes(2));
            try { read = input.ReadAsync(_buffer, 0, Math.Min(_buffer.Length, destination.Length), deadline.Token).GetAwaiter().GetResult(); }
            catch (Exception error) when (error is IOException or OperationCanceledException) { throw new HttpRequestException(null, error); }
            deadline.CancelAfter(TimeSpan.FromMinutes(5));
            if (read == 0 && _received < expected) throw new HttpRequestException();
            _received += read;
            if (_received > maximum) throw new InvalidDataException(Unusable);
            _buffer.AsSpan(0, read).CopyTo(destination);
            if (_reported.ElapsedMilliseconds >= 500)
            {
                progress?.Report($"{Downloading} · {_received / 1048576} MB");
                _reported.Restart();
            }
            return read;
        }
    }
}
