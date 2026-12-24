using System.Buffers.Binary;
using System.IO.Compression;
using System.Net;
using System.Security.Cryptography;
using RooIndustries.Optimizer;

static class ScewinSetupChecks
{
    private const string PackedSample = "AAAAUlAKhPmbsoAhqWnWJ+A+BlpfBI1T1AS6OVcFCcFVJN6duHFZMWChn/lvSXPyyOqMuhqLKWkhgP4zg2avRm3snomKC4PwPA6Jjj/tX+eekNkc/zL0suA5UbLSFBW0xXG62wbjeZqfuzjBsACskwuqBhkDEggVW5vISPAyLv4toIfI8KTg0lHrjWdWkrJNhMXxhjHfamJbwnkt2fc8c7p0dAfYPKlWIiShZvhahF8wZ9L2S0kufyDr2/gQDpR4d8c/a++0zZXib/ZEbgbPC4Iay9t68FeNmP+QwD7mwRJBde4DKJbrCTrxToNAdCAlgH3aLCM9kqW5b5hM5VZq/ALxazmyqLdkjGxiGoSI9mxnylBQS6nb9T+MJvR559nNzJTcHmr1FYhRgCJLalzF3XGZm8EYQOJjJHvBTKHEDXhZ+AvN/5UoRg+p/Hze+5owLlaxgaI1GCg87VwgZYAHNqP7w/S/lKax7gLzM0iXakldJGNTPy39rMT6ukI0FsO4nOULRHiyfAZkEHt/ln3F14vHtWIZaCVrAKCtVKKNgkDM5cLvU01iXbBoAbgyn6DPiIQdmOhZhEaLmh9n0Cxns7r76SAVzk6e4j05VHwsA7IMj42hwQ7E7LJNl5ZB9IEs2uAll7h7ok7GKAHlxpQiwxCFoA1AbdtuIMhivdPjbioQDdkNUyVMDGVjSZZWP9PnsSrPxLVLuTYtmNsjYSB3FzPRyAYsug8vp7EceEvWsOV5pe0948syWjCNbIUTxJhtqHnN1kiwbsZoWwvU/QSPcBnwKMMWSmFE6mw6dU7K3xYaaAMIdE8ZGwPx/vRSRDUoVNTMe7KnR4oUP9/9MVf/";
    private static readonly Uri Source = new("https://download.msi.com/MSI-Center.zip");

    public static async Task Run(Action<bool, string> check, string fixture)
    {
        if (File.ReadAllText(Path.Combine(fixture, "fixture-authority.txt")) != "roo-industries-firmware-cli-fixture/v1")
            throw new InvalidDataException("SCEWIN setup checks require the file-only helper fixture.");
        var root = Path.Combine(Path.GetTempPath(), "roo-industries-scewin-setup-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        try
        {
            await Reader(check, root);
            await Download(check, root);
            await Install(check, root);
        }
        finally { Directory.Delete(root, true); }
        check(!Directory.Exists(root), "SCEWIN setup checks remove every package and download fixture");
    }

    private static async Task Reader(Action<bool, string> check, string root)
    {
        byte[] ascending = Enumerable.Range(0, 256).Select(i => (byte)i).ToArray(), thirds = ascending.Where(i => i % 3 == 0).ToArray();
        byte[][] parts = [ascending, new byte[300000], ascending, .. Enumerable.Repeat("abcabcabcabc"u8.ToArray(), 20), ascending.Reverse().ToArray(),
            .. Enumerable.Repeat(new byte[] { 1, 2 }, 3000), ascending, .. Enumerable.Repeat(thirds, 4), new byte[70000], ascending];
        var sample = parts.SelectMany(part => part).ToArray();
        var unpacked = new byte[sample.Length];
        using (var stream = LzmaStream.Open(new MemoryStream(Convert.FromBase64String(PackedSample)), 93, 1048576)!)
            check(stream.ReadAtLeast(unpacked, unpacked.Length, false) == sample.Length && unpacked.SequenceEqual(sample),
                "Data packed by the reference encoder unpacks to the same bytes, near and far repeats included");
        check(LzmaStream.Open(Stream.Null, 225, 65536) is null && LzmaStream.Open(Stream.Null, 93, uint.MaxValue) is null
            && LzmaStream.Open(Stream.Null, 93, 67108865) is null && LzmaStream.Open(Stream.Null, 93, 0) is null,
            "Impossible compression settings and oversized dictionaries are refused before memory is reserved");

        var damagedStreams = 0;
        for (var seed = 0; seed < 300; seed++)
        {
            var packed = Convert.FromBase64String(PackedSample);
            new Random(seed).NextBytes(packed.AsSpan(seed % packed.Length, 3));
            using var stream = LzmaStream.Open(new MemoryStream(packed), seed % 225, 4096)!;
            int read;
            long total = 0;
            while (total < 1048576 && (read = stream.Read(unpacked, 0, 1 + seed * 7)) > 0) total += read;
            damagedStreams++;
        }
        check(damagedStreams == 300, "300 damaged streams end or go on without a failure, whatever their settings");

        byte[] first = Program(20000, 1), second = Program(150000, 2), decoy = Program(20000, 3);
        ScewinFile[] files = [Pin("first.exe", first), Pin("second.sys", second)];
        var folders = 0;
        async Task<string[]?> Read(byte[] package, params ScewinFile[] wanted)
        {
            var folder = Directory.CreateDirectory(Path.Combine(root, "read-" + folders++)).FullName;
            try
            {
                File.WriteAllBytes(Path.Combine(folder, "source.zip"), package);
                var output = Directory.CreateDirectory(Path.Combine(folder, "output")).FullName;
                using var client = new HttpClient(new Handler(_ => throw new InvalidOperationException()));
                await new ScewinSetup(client, wanted, 1).ExtractAsync(Path.Combine(folder, "source.zip"), Path.Combine(folder, "sdk.exe"), output, CancellationToken.None);
                foreach (var file in wanted)
                    if (Hash(File.ReadAllBytes(Path.Combine(output, file.Name))) != file.Hash) throw new InvalidOperationException(file.Name + " differs");
                return Directory.GetFiles(folder, "*", SearchOption.AllDirectories).Select(Path.GetFileName).Order().ToArray()!;
            }
            catch (InvalidDataException error) when (error.Message == ScewinSetup.Unusable) { return null; }
            finally { Directory.Delete(folder, true); }
        }
        var good = Package(decoy, first, second);
        check(await Read(good, files) is ["first.exe", "sdk.exe", "second.sys", "source.zip"],
            "The reader finds both pinned files through every layer, past a same-size decoy, and writes only their fixed names");
        check(await Read(Package(first, second, first, second), files) is not null, "Repeated copies of a pinned file give that one file");
        check(await Read(Package(first, decoy), files) is null && await Read(Package(), files) is null, "A package without every pinned file is refused");
        check(await Read(good, files[0], files[1] with { Hash = new string('0', 64) }) is null, "A file with another hash is refused");
        check(await Read(good, files[0], files[1] with { Length = second.Length - 1 }) is null, "A file with another size is refused");
        var refused = true;
        for (var part = 0; part < 16; part++) refused &= await Read(good[..(good.Length * part / 16)], files) is null;
        check(refused, "A package cut off at any of 16 places is refused with the one clear message");
        var random = new Random(7);
        for (var round = 0; round < 60; round++)
        {
            var damaged = good.ToArray();
            for (var i = 0; i < 4; i++) damaged[random.Next(round % 2 == 0 ? 400 : damaged.Length)] = (byte)random.Next(256);
            _ = await Read(damaged, files);
        }
        check(true, "60 damaged packages give the right files or the one clear message, never another failure");
        foreach (var field in new[] { 26, 28 })
        {
            var lengths = good.ToArray();
            BinaryPrimitives.WriteUInt16LittleEndian(lengths.AsSpan(field), ushort.MaxValue);
            check(await Read(lengths, files) is null, "A wrong " + (field == 26 ? "name" : "extra data") + " length in the package is refused");
        }
        var dictionary = good.ToArray();
        dictionary.AsSpan(dictionary.AsSpan().IndexOf("zlb\u001a"u8) + 5, 4).Fill(0xff);
        check(await Read(dictionary, files) is null, "A package asking for a 4 GB dictionary is refused");

        var endless = new Endless();
        check(!new ByteScanner(endless, 5000000, CancellationToken.None).Find("MZ"u8) && endless.Total == 5000000, "Endless contents stop at the size limit");
        using var cancellation = new CancellationTokenSource();
        var cancelled = false;
        try { new ByteScanner(new Endless(cancellation.Cancel), long.MaxValue, cancellation.Token).Find("MZ"u8); }
        catch (OperationCanceledException) { cancelled = true; }
        check(cancelled, "Cancelling stops the reader in the middle of a file");
    }

    private static async Task Download(Action<bool, string> check, string root)
    {
        var package = Enumerable.Range(0, 300000).Select(i => (byte)(i * 7)).ToArray();
        var path = Path.Combine(root, "download.zip");
        async Task<(string? Hash, string? Error, List<string> Asked)> Get(Func<HttpRequestMessage, HttpResponseMessage> respond, Uri? source = null, long limit = 300000, CancellationToken token = default)
        {
            var asked = new List<string>();
            using var client = new HttpClient(new Handler(request => { asked.Add(request.RequestUri!.AbsoluteUri); return respond(request); }));
            try { return (await new ScewinSetup(client, [], limit).DownloadAsync(source ?? Source, path, null, token), null, asked); }
            catch (Exception error) when (error is IOException or InvalidDataException or OperationCanceledException) { return (null, error.Message, asked); }
        }
        HttpResponseMessage Whole() => new(HttpStatusCode.OK) { Content = new ByteArrayContent(package) };
        HttpResponseMessage Moved(string location) => new(HttpStatusCode.Redirect) { Headers = { Location = new Uri(location, UriKind.RelativeOrAbsolute) } };

        var result = await Get(request => request.RequestUri!.Host == "download.msi.com" ? Moved("https://download-2.msi.com/a.zip") : Whole());
        check(result.Hash == Hash(package) && File.ReadAllBytes(path).SequenceEqual(package) && result.Asked[^1] == "https://download-2.msi.com/a.zip",
            "The download follows MSI's redirect to another msi.com host and records the hash of what arrived");
        File.Delete(path);
        foreach (var location in new[] { "https://example.invalid/a.zip", "https://notmsi.com/a.zip", "https://msi.com.example.invalid/a.zip", "http://download-2.msi.com/a.zip", "https://download.msi.com:8443/a.zip", "https://msi.com" + "@example.invalid/a.zip" })
        {
            result = await Get(_ => Moved(location));
            check(result.Error == ScewinSetup.Unusable && result.Asked.SequenceEqual([Source.AbsoluteUri]), "A redirect to " + location + " is refused before it is asked for anything");
            result = await Get(_ => Whole(), new Uri(location));
            check(result.Error == ScewinSetup.Unusable && result.Asked.Count == 0, "A download from " + location + " is refused");
        }
        result = await Get(_ => Moved("/again.zip"));
        check(result.Error == ScewinSetup.Unusable && result.Asked.Count == 6, "Endless redirects stop");
        check((await Get(_ => new(HttpStatusCode.NotFound))).Error == ScewinSetup.Unusable, "A missing download points to the package folder");
        check((await Get(_ => Whole(), limit: 299999)).Error == ScewinSetup.Unusable, "An oversized download is refused by its stated size");
        check((await Get(_ => new(HttpStatusCode.OK) { Content = new StreamContent(new UnreportedStream(package)) }, limit: 299999)).Error == ScewinSetup.Unusable,
            "An oversized download without a stated size stops at the limit");
        var shortened = new StreamContent(new UnreportedStream(package[..^1])) { Headers = { ContentLength = package.Length } };
        check((await Get(_ => new(HttpStatusCode.OK) { Content = shortened })).Error is { } stopped && stopped != ScewinSetup.Unusable, "A download that stops early asks to try again");
        using var cancellation = new CancellationTokenSource();
        check((await Get(_ => new(HttpStatusCode.OK) { Content = new StreamContent(new UnreportedStream(package, cancellation.Cancel)) }, token: cancellation.Token)).Hash is null,
            "Cancelling stops a running download");
        check(!File.Exists(path), "Refused, stopped and cancelled downloads leave no partial file");
    }

    private static async Task Install(Action<bool, string> check, string root)
    {
        var signed = File.ReadAllBytes(Path.Combine(System.Runtime.InteropServices.RuntimeEnvironment.GetRuntimeDirectory(), "hostpolicy.dll"));
        var probe = Directory.CreateDirectory(Path.Combine(root, "signed")).FullName;
        File.WriteAllBytes(Path.Combine(probe, "SCEWIN_64.exe"), signed);
        var publisher = ScewinProvider.Inspect(probe).Publisher.Split(',')[0];
        var pin = Pin("SCEWIN_64.exe", signed) with { Publisher = publisher };
        var packages = Path.Combine(root, "packages");
        ScewinSetup Setup(byte[] package, ScewinFile file, Func<HttpResponseMessage>? respond = null) =>
            new(new HttpClient(new Handler(_ => respond?.Invoke() ?? new(HttpStatusCode.OK) { Content = new ByteArrayContent(package) })), [file], 104857600);
        var good = Package(signed);
        var installed = await Setup(good, pin).InstallAsync(packages);
        var manifest = OperationFiles.Read<FirmwarePackage>(Path.Combine(installed, "package.json"));
        check(manifest.Files is [{ Name: "SCEWIN_64.exe" }] && manifest.Signature == "Valid" && File.ReadAllBytes(Path.Combine(installed, "SCEWIN_64.exe")).SequenceEqual(signed),
            "Automatic setup downloads, unpacks and publishes the signed file with its package manifest");
        check(Directory.GetDirectories(packages).SequenceEqual([installed]) && !File.Exists(Path.Combine(packages, "setup.lock")),
            "Successful setup removes download and extraction files and releases the setup lock");
        check(File.ReadAllText(Path.Combine(installed, "source.json")).Contains(Hash(good), StringComparison.Ordinal) && new ScewinProvider(installed).PackageFingerprint.Length == 64,
            "The installed package retains download provenance and passes the existing provider checks");

        async Task Refuses(ScewinSetup setup, string message, IProgress<string>? progress = null, CancellationToken token = default)
        {
            var rejected = false;
            try { await setup.InstallAsync(packages, progress, token); }
            catch (Exception error) when (error is OperationCanceledException ? token.IsCancellationRequested : error is IOException or InvalidDataException) { rejected = true; }
            check(rejected && Directory.GetDirectories(packages).SequenceEqual([installed]), message + ", and the installed package stays alone");
        }
        using (OperationFiles.Lock(Path.Combine(packages, "setup"))) await Refuses(Setup(good, pin), "Concurrent setup cannot publish a second package");
        var unsigned = Program(20000, 4);
        await Refuses(Setup(Package(unsigned), Pin("SCEWIN_64.exe", unsigned) with { Publisher = publisher }), "Automatic setup refuses an unsigned program even with the pinned hash");
        await Refuses(Setup(good, pin with { Publisher = "CN=Another publisher" }), "Automatic setup refuses another publisher's signature");
        await Refuses(Setup(Package(unsigned), pin), "A package without the pinned file activates nothing");
        await Refuses(Setup(good, pin, () => new(HttpStatusCode.NotFound)), "A missing download activates nothing");
        using var cancellation = new CancellationTokenSource();
        await Refuses(Setup(good, pin), "Cancelling while unpacking removes every partial file",
            new Report(status => { if (status.StartsWith("Extracting", StringComparison.Ordinal)) cancellation.Cancel(); }), cancellation.Token);
        var retry = await Setup(good, pin).InstallAsync(packages);
        check(new ScewinProvider(retry).PackageFingerprint == new ScewinProvider(installed).PackageFingerprint, "Retry after a failure produces the same complete verified package");
    }

    private static string Hash(byte[] bytes) => Convert.ToHexString(SHA256.HashData(bytes));
    private static ScewinFile Pin(string name, byte[] bytes) => new(name, bytes.Length, Hash(bytes), "CN=Fixture");

    private static byte[] Program(int length, int seed)
    {
        var bytes = new byte[length];
        new Random(seed).NextBytes(bytes.AsSpan(1024));
        for (var i = 1024; i < length - 5; i += 97) (bytes[i], bytes[i + 4]) = (0xe8, (byte)(i % 2 == 0 ? 0 : 0xff));
        "MZ"u8.CopyTo(bytes);
        bytes[60] = 128;
        "PE\0\0"u8.CopyTo(bytes.AsSpan(128));
        BinaryPrimitives.WriteUInt16LittleEndian(bytes.AsSpan(132), 0x8664);
        BinaryPrimitives.WriteInt32LittleEndian(bytes.AsSpan(296), length - 512);
        BinaryPrimitives.WriteInt32LittleEndian(bytes.AsSpan(300), 512);
        return bytes;
    }

    private static byte[] Package(params byte[][] files)
    {
        byte[] Installer(byte[] content) => [.. "MZ"u8, .. new byte[1000], .. Block(content)];
        var engine = Installer([.. "BIOSData MZ"u8, .. new byte[5000], .. files.SelectMany(Filter), .. new byte[5000]]);
        byte[] sdk = [.. Installer("MZ library without a nested installer"u8.ToArray()), .. Block("notes"u8.ToArray()), .. Block(Filter(engine)), .. new byte[500]];
        var bundle = Zip("MSI%20Center_x64.appx", Zip("DCv2/Package/MSI%20Center%20SDK.exe", sdk, CompressionLevel.Optimal), CompressionLevel.NoCompression);
        return Zip("MSI Center_1.0.exe", Installer([.. "MZ helper"u8, .. bundle]), CompressionLevel.NoCompression);
    }

    private static byte[] Zip(string name, byte[] bytes, CompressionLevel level)
    {
        using var memory = new MemoryStream();
        using (var zip = new ZipArchive(memory, ZipArchiveMode.Create, true))
        using (var output = zip.CreateEntry(name, level).Open()) output.Write(bytes);
        return memory.ToArray();
    }

    private static byte[] Filter(byte[] program)
    {
        var bytes = program.ToArray();
        for (var start = 0; start < bytes.Length; start += 65536)
            for (var i = start; i < Math.Min(start + 65536, bytes.Length) - 4;)
            {
                if (bytes[i++] is not (0xe8 or 0xe9)) continue;
                if (bytes[i + 3] is 0 or 0xff)
                {
                    var value = bytes[i] | bytes[i + 1] << 8 | bytes[i + 2] << 16;
                    if ((value & 0x800000) != 0) bytes[i + 3] ^= 0xff;
                    value += i + 4;
                    (bytes[i], bytes[i + 1], bytes[i + 2]) = ((byte)value, (byte)(value >> 8), (byte)(value >> 16));
                }
                i += 4;
            }
        return bytes;
    }

    private static byte[] Block(byte[] content)
    {
        var output = new List<byte>([.. "zlb\u001a"u8, 0, 0, 0, 1, 0]);
        var odds = new Dictionary<int, uint>();
        ulong low = 0;
        var range = uint.MaxValue;
        var held = new List<byte> { 0 };
        void Shift()
        {
            if (low < 0xff000000 || low > uint.MaxValue)
            {
                output.AddRange(held.Select(value => (byte)(value + (low >> 32))));
                held.Clear();
                held.Add((byte)(low >> 24));
            }
            else held.Add(0xff);
            low = (low & 0xffffff) << 8;
        }
        void Bit(int index, int bit)
        {
            var chance = odds.GetValueOrDefault(index, 1024u);
            var bound = (range >> 11) * chance;
            if (bit == 0) (range, odds[index]) = (bound, chance + (2048 - chance >> 5));
            else (low, range, odds[index]) = (low + bound, range - bound, chance - (chance >> 5));
            while (range < 1 << 24) { range <<= 8; Shift(); }
        }
        foreach (var value in content)
        {
            Bit(0, 0);
            for (int symbol = 1, i = 7; i >= 0; i--)
            {
                var bit = value >> i & 1;
                Bit(symbol, bit);
                symbol = symbol << 1 | bit;
            }
        }
        for (var i = 0; i < 5; i++) Shift();
        return output.ToArray();
    }

    private sealed class Report(Action<string> report) : IProgress<string>
    {
        void IProgress<string>.Report(string value) => report(value);
    }

    private sealed class Endless(Action? onRead = null) : ForwardStream
    {
        public long Total { get; private set; }
        public override int Read(Span<byte> destination) => throw new NotSupportedException();
        public override int Read(byte[] buffer, int offset, int count)
        {
            onRead?.Invoke();
            buffer.AsSpan(offset, count).Clear();
            Total += count;
            return count;
        }
    }

    private sealed class Handler(Func<HttpRequestMessage, HttpResponseMessage> respond) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) => Task.FromResult(respond(request));
    }

    private sealed class UnreportedStream(byte[] bytes, Action? onRead = null) : MemoryStream(bytes)
    {
        public override bool CanSeek => false;
        public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
        {
            var read = base.ReadAsync(buffer, cancellationToken);
            onRead?.Invoke();
            return read;
        }
    }
}
