#nullable enable
using System.Diagnostics;
using System.Net.Http;
using System.Runtime.InteropServices;
using System.Security.Cryptography;

namespace RooIndustries.Optimizer;

public sealed class ScewinSetup
{
    internal const string Unusable = "The app couldn't get SCEWIN from MSI's download. If you have SCEWIN, "
        + "open \"Use your own SCEWIN folder\" and select \"Pick package folder\".";
    private static readonly HttpClient Client = new(new SocketsHttpHandler { AllowAutoRedirect = false }) { Timeout = TimeSpan.FromMinutes(30) };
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

    public ScewinSetup() : this(Client, Files, ScewinPackage.MaximumFile) { }
    internal ScewinSetup(HttpClient client, ScewinFile[] files, long maximumDownload)
    {
        _client = client; _files = files; _maximumDownload = maximumDownload;
    }

    public async Task<string> InstallAsync(string packagesRoot, IProgress<string>? progress = null, CancellationToken cancellation = default)
    {
        if (!OperatingSystem.IsWindows() || RuntimeInformation.OSArchitecture != Architecture.X64)
            throw new PlatformNotSupportedException("Automatic SCEWIN setup requires Windows on an x64 PC.");
        packagesRoot = Path.GetFullPath(packagesRoot);
        using var operation = OperationFiles.Lock(Path.Combine(packagesRoot, "setup"));
        var staging = Path.Combine(packagesRoot, ".setup-" + Guid.NewGuid().ToString("N"));
#if GOVERNOR_TEST_HOOKS
        TestStorage.Data(staging);
#endif
        Directory.CreateDirectory(staging);
        try
        {
            var archive = Path.Combine(staging, "source.zip");
            var hash = await DownloadAsync(Package, archive, progress, cancellation).ConfigureAwait(false);
            progress?.Report("Extracting SCEWIN and its matching driver…");
            var extracted = Directory.CreateDirectory(Path.Combine(staging, "package")).FullName;
            await ExtractAsync(archive, Path.Combine(staging, "sdk.exe"), extracted, cancellation).ConfigureAwait(false);
            progress?.Report("Verifying SCEWIN and driver signatures…");
            var package = await Task.Run(() => ScewinProvider.Inspect(extracted, _files), cancellation).ConfigureAwait(false);
            cancellation.ThrowIfCancellationRequested();
            var destination = ScewinProvider.SetUp(extracted, package, packagesRoot);
            try
            {
                OperationFiles.Write(Path.Combine(destination, "source.json"), new { url = Package, sha256 = hash, acquiredAt = DateTimeOffset.UtcNow });
                return destination;
            }
            catch { Directory.Delete(destination, true); throw; }
        }
        finally { Directory.Delete(staging, true); }
    }

    internal async Task ExtractAsync(string archive, string installer, string destination, CancellationToken cancellation)
    {
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        deadline.CancelAfter(TimeSpan.FromMinutes(5));
        try
        {
            if (!await Task.Run(() => ScewinPackage.Extract(archive, installer, _files, destination, deadline.Token), deadline.Token))
                throw new InvalidDataException(Unusable);
        }
        catch (Exception error) when (error is InvalidDataException || error is OperationCanceledException && !cancellation.IsCancellationRequested)
        {
            throw new InvalidDataException(Unusable, error);
        }
    }

    internal async Task<string> DownloadAsync(Uri uri, string destination, IProgress<string>? progress, CancellationToken cancellation)
    {
        const string label = "Downloading SCEWIN package";
        progress?.Report(label + "…");
        using var response = await GetAsync(uri, cancellation);
        var expected = response.Content.Headers.ContentLength;
        if (!response.IsSuccessStatusCode || expected > _maximumDownload) throw new InvalidDataException(Unusable);
        using var stalled = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
        try
        {
            await using var input = await response.Content.ReadAsStreamAsync(cancellation);
            await using var output = new FileStream(destination, FileMode.CreateNew, FileAccess.Write, FileShare.None, 131072, true);
            using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            var buffer = new byte[131072];
            long received = 0;
            var reported = Stopwatch.StartNew();
            while (true)
            {
                stalled.CancelAfter(TimeSpan.FromMinutes(2));
                var read = await input.ReadAsync(buffer, stalled.Token);
                if (read == 0) break;
                received += read;
                if (received > _maximumDownload) throw new InvalidDataException(Unusable);
                hash.AppendData(buffer, 0, read);
                await output.WriteAsync(buffer.AsMemory(0, read), cancellation);
                if (reported.ElapsedMilliseconds >= 500)
                {
                    var size = expected is > 0 ? $"{received * 100 / expected}% ({received / 1048576} / {expected / 1048576} MB)" : $"{received / 1048576} MB";
                    progress?.Report($"{label} · {size}");
                    reported.Restart();
                }
            }
            if (expected is not null && received != expected) throw new InvalidDataException("The SCEWIN download stopped early. Try again.");
            return Convert.ToHexString(hash.GetHashAndReset());
        }
        catch (OperationCanceledException) when (!cancellation.IsCancellationRequested)
        {
            File.Delete(destination);
            throw new TimeoutException("The SCEWIN download stopped responding. Try again.");
        }
        catch { File.Delete(destination); throw; }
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
}
