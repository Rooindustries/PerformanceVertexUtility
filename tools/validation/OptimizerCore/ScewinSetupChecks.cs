using System.Buffers.Binary;
using System.IO.Compression;
using System.Net;
using System.Security.Cryptography;
using RooIndustries.Optimizer;

static class ScewinSetupChecks
{
    private const string PackedSample = "AAAAUlAKhPmbsoAhqWnWJ+A+BlpfBI1T1AS6OVcFCcFVJN6duHFZMWChn/lvSXPyyOqMuhqLKWkhgP4zg2avRm3snomKC4PwPA6Jjj/tX+eekNkc/zL0suA5UbLSFBW0xXG62wbjeZqfuzjBsACskwuqBhkDEggVW5vISPAyLv4toIfI8KTg0lHrjWdWkrJNhMXxhjHfamJbwnkt2fc8c7p0dAfYPKlWIiShZvhahF8wZ9L2S0kufyDr2/gQDpR4d8c/a++0zZXib/ZEbgbPC4Iay9t68FeNmP+QwD7mwRJBde4DKJbrCTrxToNAdCAlgH3aLCM9kqW5b5hM5VZq/ALxazmyqLdkjGxiGoSI9mxnylBQS6nb9T+MJvR559nNzJTcHmr1FYhRgCJLalzF3XGZm8EYQOJjJHvBTKHEDXhZ+AvN/5UoRg+p/Hze+5owLlaxgaI1GCg87VwgZYAHNqP7w/S/lKax7gLzM0iXakldJGNTPy39rMT6ukI0FsO4nOULRHiyfAZkEHt/ln3F14vHtWIZaCVrAKCtVKKNgkDM5cLvU01iXbBoAbgyn6DPiIQdmOhZhEaLmh9n0Cxns7r76SAVzk6e4j05VHwsA7IMj42hwQ7E7LJNl5ZB9IEs2uAll7h7ok7GKAHlxpQiwxCFoA1AbdtuIMhivdPjbioQDdkNUyVMDGVjSZZWP9PnsSrPxLVLuTYtmNsjYSB3FzPRyAYsug8vp7EceEvWsOV5pe0948syWjCNbIUTxJhtqHnN1kiwbsZoWwvU/QSPcBnwKMMWSmFE6mw6dU7K3xYaaAMIdE8ZGwPx/vRSRDUoVNTMe7KnR4oUP9/9MVf/";
    private const string WrappedSample = "AAAAUlAKhPmbsoAhqWnWJ+A+BlpfBI1T1AS6OVcFCcFVJN6duHFZMWChn/lvSXPyyOqMuhqLKWkhgP4zg2avRm3snomKC4PwPA6Jjj/tX+eekNkc/zL0suA5UbLSFBW0xXG62wbjeZqfuzjBsACskwuqBhkDEggVW5vISPAyLv4toIfI8KTg0lHrjWdWkrJNhMXxhjHfamJbwnkt2fc8c7p0dAfYPKlWIiShZvhahF8wZ9L2S0kufyDr2/gQDpR4d8c/a++0zZXib/ZEbgbPC4Iay9t68FeNmP+QwD7mwRJBde4DKJbrE/Y9dTYqYJpHXl+drxmqxV1z7GLti0oHPy+7UZMwxq3+wEeHXoArl0IvG2m1AEl7H1OvwjjXMlbE89qU/Uj8x6XI5jPTGE89g4GoFcF5zYO+afp7pWK/4wnTKP1wEMDeNGYRvGYH4mSILY66JdgIuYEB9uXg3Mvp+rSY7V8tJt/37qJqKM+M8M5e++iqq210iMV6ln1s8kDkDuMtA5wmyYXTapNN5I9uehs+uWpR6Jur9sEeAJHFy9zUiFiGhHm6bFAlw8Ld+8jRQvcQkIWNcbIeagbnQl5bWSmWVpYqRqDOsQkZxSVSpAw5rOPuqwi57L3b5rVcrM9VCVjVXgZKC7EmeCv//NRH0g==";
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
        var wrapped = Enumerable.Range(0, 100).SelectMany(i => ascending.Skip(i * 37 % 256)).ToArray();
        using (var stream = LzmaStream.Open(new MemoryStream(Convert.FromBase64String(WrappedSample)), 93, 4096)!)
            check(stream.ReadAtLeast(unpacked, wrapped.Length, false) == wrapped.Length && unpacked.AsSpan(0, wrapped.Length).SequenceEqual(wrapped),
                "Data packed by another LZMA encoder with a 4 KB dictionary unpacks to the same 13 KB, across the end of the dictionary");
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
                var output = Directory.CreateDirectory(Path.Combine(folder, "output")).FullName;
                using var client = new HttpClient(new Handler(_ => new(HttpStatusCode.OK) { Content = new ByteArrayContent(package) }));
                await new ScewinSetup(client, wanted, package.Length).DownloadAsync(Source, Path.Combine(folder, "sdk.exe"), output, null, CancellationToken.None);
                foreach (var file in wanted)
                    if (Hash(File.ReadAllBytes(Path.Combine(output, file.Name))) != file.Hash) throw new InvalidOperationException(file.Name + " differs");
                return Directory.GetFiles(folder, "*", SearchOption.AllDirectories).Select(Path.GetFileName).Order().ToArray()!;
            }
            catch (InvalidDataException error) when (error.Message == ScewinSetup.Unusable) { return null; }
            finally { Directory.Delete(folder, true); }
        }
        var good = Package(decoy, first, second);
        check(await Read(good, files) is ["first.exe", "sdk.exe", "second.sys"],
            "The reader finds both pinned files through every layer, past a same-size decoy, and writes only their fixed names");
        check(await Read(Package(first, second, first, second), files) is not null, "Repeated copies of a pinned file give that one file");
        check(await Read(Package(first, decoy), files) is null && await Read(Package(), files) is null, "A package without every pinned file is refused");
        check(await Read(good, files[0], files[1] with { Hash = new string('0', 64) }) is null, "A file with another hash is refused");
        check(await Read(good, files[0], files[1] with { Length = second.Length - 1 }) is null, "A file with another size is refused");
        var refused = true;
        for (var part = 0; part < 16; part++) refused &= await Read(good[..(good.Length * part / 16)], files) is null;
        check(refused, "A package cut off at any of 16 places is refused with the one clear message");
        var other = Program(150000, 5);
        bool Search(long allowance, params byte[][][] engines)
        {
            var folder = Directory.CreateDirectory(Path.Combine(root, "read-" + folders++)).FullName;
            return ScewinPackage.Extract(new MemoryStream(Bundle(engines)), Path.Combine(folder, "sdk.exe"), long.MaxValue, files, folder, CancellationToken.None, allowance);
        }
        check(Search(600000, [first, second]) && Search(1200000, [decoy, other], [first, second]) && !Search(600000, [decoy, other], [first, second]),
            "Every installer in the package uses up the same allowance, those without the files included");
        check(Search(1200000, [first], [second]), "Pinned files found in different installers count together");
        var random = new Random(7);
        var noise = new byte[150000];
        random.NextBytes(noise);
        var nested = Block(Block(noise)[9..])[9..];
        bool Nested(long allowance)
        {
            var left = new Allowance(allowance);
            var outer = new ByteScanner(LzmaStream.Open(new MemoryStream(nested), 0, 65536)!, long.MaxValue, CancellationToken.None, left);
            return outer.Fill(1) && new ByteScanner(LzmaStream.Open(outer, 0, 65536)!, long.MaxValue, CancellationToken.None, left).Fill(1);
        }
        check(Nested(196608) && !Nested(196607) && !Nested(131072), "A read that needs more input for itself can't go past the shared allowance, not even by one byte");
        var between = Directory.CreateDirectory(Path.Combine(root, "between")).FullName;
        byte[] contents = [.. Filter(first), .. new byte[50000], .. Filter(decoy)];
        using var midway = new CancellationTokenSource();
        var blocks = 0;
        var stopped = false;
        try { ScewinPackage.Save(new(new UnreportedStream(contents, () => { if (++blocks == 2) midway.Cancel(); }), long.MaxValue, midway.Token), [files[0], Pin("third.sys", decoy)], between, midway.Token); }
        catch (OperationCanceledException) { stopped = true; }
        check(stopped && Directory.GetFiles(between).Select(Path.GetFileName).SequenceEqual(["first.exe"]), "Cancelling between two unpacked files stops the reader before it writes the second one");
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
        const string done = "done";
        var wanted = Program(150000, 1);
        var file = Pin("first.exe", wanted);
        var package = Bundle([wanted], [Program(600000, 2)]);
        async Task<(string Result, List<string> Asked)> Get(Func<HttpRequestMessage, HttpResponseMessage> respond, Uri? source = null, long? limit = null, long free = long.MaxValue, CancellationToken token = default)
        {
            var asked = new List<string>();
            return (await Fetch(new Handler(request => { asked.Add(request.RequestUri!.AbsoluteUri); return respond(request); }), 100000, source ?? Source, limit, free, token), asked);
        }
        async Task<string> Fetch(HttpMessageHandler handler, int timeout, Uri source, long? limit = null, long free = long.MaxValue, CancellationToken token = default)
        {
            var output = Directory.CreateDirectory(Path.Combine(root, "download")).FullName;
            using var client = new HttpClient(handler) { Timeout = TimeSpan.FromMilliseconds(timeout) };
            try
            {
                await new ScewinSetup(client, [file], limit ?? package.Length, _ => free).DownloadAsync(source, Path.Combine(output, "sdk.exe"), output, null, token);
                return Hash(File.ReadAllBytes(Path.Combine(output, file.Name))) == file.Hash ? done : "wrong file";
            }
            catch (OperationCanceledException) { return "canceled"; }
            catch (Exception error) when (error is IOException or InvalidDataException) { return error.Message; }
            finally { Directory.Delete(output, true); }
        }
        HttpResponseMessage Whole() => new(HttpStatusCode.OK) { Content = new ByteArrayContent(package) };
        HttpResponseMessage Moved(string location) => new(HttpStatusCode.Redirect) { Headers = { Location = new Uri(location, UriKind.RelativeOrAbsolute) } };

        var result = await Get(request => request.RequestUri!.Host == "download.msi.com" ? Moved("https://download-2.msi.com/a.zip") : Whole());
        check(result.Result == done && result.Asked[^1] == "https://download-2.msi.com/a.zip", "The download follows MSI's redirect to another msi.com host and unpacks the pinned file");
        foreach (var location in new[] { "https://example.invalid/a.zip", "https://notmsi.com/a.zip", "https://msi.com.example.invalid/a.zip", "http://download-2.msi.com/a.zip", "https://download.msi.com:8443/a.zip", "https://msi.com" + "@example.invalid/a.zip" })
        {
            result = await Get(_ => Moved(location));
            check(result.Result == ScewinSetup.Unusable && result.Asked.SequenceEqual([Source.AbsoluteUri]), "A redirect to " + location + " is refused before it is asked for anything");
            result = await Get(_ => Whole(), new Uri(location));
            check(result.Result == ScewinSetup.Unusable && result.Asked.Count == 0, "A download from " + location + " is refused");
        }
        result = await Get(_ => Moved("/again.zip"));
        check(result.Result == ScewinSetup.Unusable && result.Asked.Count == 6, "Endless redirects stop");
        check((await Get(_ => new(HttpStatusCode.NotFound))).Result == ScewinSetup.Unusable, "A missing download points to the package folder");
        var reads = 0;
        HttpResponseMessage Counted() => new(HttpStatusCode.OK) { Content = new StreamContent(new UnreportedStream(package, () => reads++)) { Headers = { ContentLength = package.Length } } };
        check((await Get(_ => Counted(), limit: package.Length - 1)).Result == ScewinSetup.Unusable && reads == 0, "An oversized download is refused by its stated size, before any of it is read");
        check((await Get(_ => Counted(), free: package.Length - 1)).Result.StartsWith("Free at least 0", StringComparison.Ordinal) && reads == 0,
            "A drive without room for the download's size is refused with the space needed, before any of it is read");
        check((await Get(_ => Counted(), free: package.Length)).Result == done && reads > 0, "A drive with room for the download's size is enough");
        HttpResponseMessage Unsized() => new(HttpStatusCode.OK) { Content = new StreamContent(new UnreportedStream(package, () => reads++)) };
        check((await Get(_ => Unsized(), limit: package.Length / 8)).Result == ScewinSetup.Unusable, "An oversized download without a stated size stops at the limit");
        reads = 0;
        check((await Get(_ => Unsized(), free: package.Length - 1)).Result.StartsWith("Free at least 0", StringComparison.Ordinal) && reads == 0,
            "A download without a stated size needs room for the largest one, before any of it is read");
        check((await Get(_ => Unsized(), free: package.Length)).Result == done && reads > 0, "A download without a stated size works when there is that much room");
        HttpResponseMessage Shortened(int length) => new(HttpStatusCode.OK) { Content = new StreamContent(new UnreportedStream(package[..length])) { Headers = { ContentLength = package.Length } } };
        check((await Get(_ => Shortened(package.Length / 8))).Result == ScewinSetup.Interrupted, "A download that stops early asks to try again");
        check((await Get(_ => Shortened(package.Length * 3 / 4))).Result == done, "Setup has its files before the rest of the download arrives, and doesn't wait for it");
        var reply = "HTTP/1.1 200 OK\r\nContent-Length: 300000\r\n\r\npart"u8.ToArray();
        check(await Fetch(new PlainHttp(_ => new(new Reply(reply))), 100000, Source) == ScewinSetup.Interrupted, "A connection dropped in the middle of the download asks to try again");
        check(await Fetch(new PlainHttp(_ => throw new System.Net.Sockets.SocketException(10065)), 100000, Source) == ScewinSetup.Interrupted, "A connection that can't be made asks to try again");
        async ValueTask<Stream> Silent(CancellationToken token) { await Task.Delay(Timeout.Infinite, token); return Stream.Null; }
        check(await Fetch(new PlainHttp(Silent), 200, Source) == ScewinSetup.Interrupted, "A server that never answers asks to try again instead of reading as canceled");
        using (var impatient = new CancellationTokenSource(200))
            check(await Fetch(new PlainHttp(Silent), 100000, Source, token: impatient.Token) == "canceled", "Cancelling while the server doesn't answer stays a cancel");
        check(await Fetch(new Handler(_ => new(HttpStatusCode.OK) { Content = new StreamContent(new UnreportedStream(package, () => Thread.Sleep(300))) }), 600, Source) == done,
            "A slow download that keeps moving is not cut off");
        using var cancellation = new CancellationTokenSource();
        check((await Get(_ => new(HttpStatusCode.OK) { Content = new StreamContent(new UnreportedStream(package, cancellation.Cancel)) }, token: cancellation.Token)).Result == "canceled",
            "Cancelling stops a running download");
    }

    private static async Task Install(Action<bool, string> check, string root)
    {
        var signed = File.ReadAllBytes(Path.Combine(System.Runtime.InteropServices.RuntimeEnvironment.GetRuntimeDirectory(), "hostpolicy.dll"));
        var probe = Directory.CreateDirectory(Path.Combine(root, "signed")).FullName;
        File.WriteAllBytes(Path.Combine(probe, "SCEWIN_64.exe"), signed);
        var publisher = ScewinProvider.Inspect(probe).Publisher.Split(',')[0];
        var pin = Pin("SCEWIN_64.exe", signed) with { Publisher = publisher };
        var packages = Path.Combine(root, "packages");
        ScewinSetup Setup(byte[] package, ScewinFile file, Func<HttpResponseMessage>? respond = null, params ScewinFile[] more) =>
            new(new HttpClient(new Handler(_ => respond?.Invoke() ?? new(HttpStatusCode.OK) { Content = new ByteArrayContent(package) })), [file, .. more], 104857600);
        var good = Package(signed);
        var installed = await Setup(good, pin).InstallAsync(packages);
        var manifest = OperationFiles.Read<FirmwarePackage>(Path.Combine(installed, "package.json"));
        check(manifest.Files is [{ Name: "SCEWIN_64.exe" }] && manifest.Signature == "Valid" && File.ReadAllBytes(Path.Combine(installed, "SCEWIN_64.exe")).SequenceEqual(signed),
            "Automatic setup downloads, unpacks and publishes the signed file with its package manifest");
        check(Directory.GetDirectories(packages).SequenceEqual([installed]) && !File.Exists(Path.Combine(packages, "setup.lock")),
            "Successful setup removes download and extraction files and releases the setup lock");
        check(File.ReadAllText(Path.Combine(installed, "source.json")).Contains("MSI-Center.zip", StringComparison.Ordinal) && new ScewinProvider(installed).PackageFingerprint.Length == 64,
            "The installed package retains download provenance and passes the existing provider checks");

        string Folder(string name, string file)
        {
            var folder = Directory.CreateDirectory(Path.Combine(packages, name)).FullName;
            File.WriteAllText(Path.Combine(folder, file), "left");
            return folder;
        }
        string Leftover() => Path.Combine(packages, ".setup-" + Guid.NewGuid().ToString("N"));
        var kept = Folder(".setup-notes", "keep.txt");
        var old = Folder(Leftover(), "source.zip");
        var busy = Folder(Leftover(), "source.zip");
        var link = Leftover();
        AliasOwnershipChecks.Junction(link, kept);
        AliasOwnershipChecks.Junction(Path.Combine(old, "package"), kept);
        string second;
        using (File.Open(Path.Combine(busy, "source.zip"), FileMode.Open, FileAccess.Read, FileShare.None)) second = await Setup(good, pin).InstallAsync(packages);
        check(!Directory.Exists(old) && Directory.GetDirectories(packages).Order().SequenceEqual(new[] { installed, second, kept, busy, link }.Order())
            && File.ReadAllText(Path.Combine(kept, "keep.txt")) == "left",
            "Setup removes what an interrupted one left, keeps links, their targets and other folders, and goes on past a leftover in use");
        Directory.Delete(link);
        foreach (var folder in new[] { second, kept, busy }) Directory.Delete(folder, true);

        async Task<Exception?> Refuses(ScewinSetup setup, string message, IProgress<string>? progress = null, CancellationToken token = default)
        {
            Exception? rejected = null;
            try { await setup.InstallAsync(packages, progress, token); }
            catch (Exception error) when (error is OperationCanceledException ? token.IsCancellationRequested : error is IOException or InvalidDataException) { rejected = error; }
            check(rejected is not null && Directory.GetDirectories(packages).SequenceEqual([installed]), message + ", and the installed package stays alone");
            return rejected;
        }
        IProgress<string> At(string step, Action act) => new Report(status => { if (status.StartsWith(step, StringComparison.Ordinal)) act(); });
        using (OperationFiles.Lock(Path.Combine(packages, "setup"))) await Refuses(Setup(good, pin), "Concurrent setup cannot publish a second package");
        var unsigned = Program(20000, 4);
        await Refuses(Setup(Package(unsigned), Pin("SCEWIN_64.exe", unsigned) with { Publisher = publisher }), "Automatic setup refuses an unsigned program even with the pinned hash");
        await Refuses(Setup(good, pin with { Publisher = "CN=Another publisher" }), "Automatic setup refuses another publisher's signature");
        var altered = signed.ToArray();
        altered[altered.Length / 2] ^= 1;
        check((await Refuses(Setup(Package(altered), Pin("SCEWIN_64.exe", altered) with { Publisher = publisher }), "Automatic setup refuses a program whose signature isn't valid"))?.Message == ScewinSetup.Unusable
            && (await Refuses(Setup(Package(signed, altered), pin, null, Pin("amifldrv64.sys", altered) with { Publisher = publisher }), "Automatic setup refuses a driver whose signature isn't valid"))?.Message == ScewinSetup.Unusable,
            "The right name, hash and publisher don't make up for a signature that isn't valid");
        await Refuses(Setup(Package(unsigned), pin), "A package without the pinned file activates nothing");
        await Refuses(Setup(good, pin, () => new(HttpStatusCode.NotFound)), "A missing download activates nothing");
        using var cancellation = new CancellationTokenSource();
        var arrived = 0;
        await Refuses(Setup(good, pin, () => new(HttpStatusCode.OK) { Content = new StreamContent(new UnreportedStream(good, () => { if (++arrived == 3) cancellation.Cancel(); })) }),
            "Cancelling while unpacking removes every partial file", null, cancellation.Token);
        var half = good[..(good.Length / 2)];
        check((await Refuses(Setup(good, pin, () => new(HttpStatusCode.OK) { Content = new StreamContent(new UnreportedStream(half)) { Headers = { ContentLength = good.Length } } }), "A download that stops halfway leaves nothing behind"))?.Message == ScewinSetup.Interrupted
            && (await Refuses(Setup(half, pin), "A damaged download leaves nothing behind"))?.Message == ScewinSetup.Unusable,
            "A stopped download asks to try again and a damaged one points to the package folder");
        using var late = new CancellationTokenSource();
        check(await Refuses(Setup(good, pin), "Cancelling during the signature check publishes nothing", At("Verifying", late.Cancel), late.Token) is OperationCanceledException,
            "A cancel during the signature check stays a cancel");
        var (blocks, partial) = (0, false);
        check((await Refuses(Setup(good, pin, () => new(HttpStatusCode.OK) { Content = new StreamContent(new UnreportedStream(good, () => { if (++blocks == 3) Thread.Sleep(600); })) }), "A drive that fills up while unpacking leaves nothing behind", At("Downloading SCEWIN package ·", () =>
            {
                partial = Directory.GetFiles(packages, "*.exe", SearchOption.AllDirectories).Any(path => !path.StartsWith(installed, StringComparison.Ordinal));
                if (partial) throw new IOException("raw", unchecked((int)0x80070070));
            })))?.Message.Contains("ran out of space", StringComparison.Ordinal) == true && partial,
            "A full drive says that it ran out of space");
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

    private static byte[] Package(params byte[][] files) => Bundle(files);

    private static byte[] Bundle(params byte[][][] installers)
    {
        byte[] Installer(byte[] content) => [.. "MZ"u8, .. new byte[1000], .. Block(content)];
        byte[] Engine(byte[][] files) => Installer([.. "BIOSData MZ"u8, .. new byte[5000], .. files.SelectMany(Filter), .. new byte[5000]]);
        byte[] sdk = [.. Installer("MZ library without a nested installer"u8.ToArray()), .. Block("notes"u8.ToArray()), .. installers.SelectMany(files => Block(Filter(Engine(files)))), .. new byte[500]];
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

    private sealed class PlainHttp(Func<CancellationToken, ValueTask<Stream>> connect)
        : DelegatingHandler(new SocketsHttpHandler { UseProxy = false, ConnectCallback = (_, token) => connect(token) })
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            request.RequestUri = new UriBuilder(request.RequestUri!) { Scheme = "http", Port = 80 }.Uri;
            return base.SendAsync(request, cancellationToken);
        }
    }

    private sealed class Reply(byte[] bytes) : MemoryStream(bytes)
    {
        public override ValueTask WriteAsync(ReadOnlyMemory<byte> buffer, CancellationToken cancellationToken = default) => ValueTask.CompletedTask;
    }

    private sealed class UnreportedStream(byte[] bytes, Action? onRead = null) : MemoryStream(bytes)
    {
        public override bool CanSeek => false;
        public override int Read(byte[] buffer, int offset, int count)
        {
            var read = base.Read(buffer, offset, count);
            onRead?.Invoke();
            return read;
        }
    }
}
