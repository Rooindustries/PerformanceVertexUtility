#nullable enable
using System.Buffers.Binary;
using System.IO.Compression;
using System.Security.Cryptography;

namespace RooIndustries.Optimizer;

internal sealed record ScewinFile(string Name, int Length, string Hash, string Publisher);

internal static class ScewinPackage
{
    internal const long MaximumFile = 1073741824;
    private const long MaximumUnpacked = 2147483648;
    private const long MaximumProgram = 4194304;
    private const long MaximumSearch = 536870912;
    private const int HeaderLength = 4096;

    public static bool Extract(Stream source, string installer, long maximumInstaller, ScewinFile[] files, string destination, CancellationToken cancellation, long allowance = MaximumSearch)
    {
        using var download = new ByteScanner(source, MaximumFile, cancellation);
        using var center = OpenEntry(download, ".exe"u8);
        if (center is null) return false;
        using var setup = new ByteScanner(center, MaximumFile, cancellation);
        if (NextBlock(setup) is not { } bundle) return false;
        using var unpacked = new ByteScanner(bundle, MaximumUnpacked, cancellation);
        using var sdk = OpenEntry(unpacked, "DCv2/Package/MSI%20Center%20SDK.exe"u8);
        if (sdk is null) return false;
        using var stored = new FileStream(installer, FileMode.CreateNew, FileAccess.ReadWrite, FileShare.None, 0);
        var arriving = new StoringStream(new ByteScanner(sdk, maximumInstaller, cancellation), stored);
        var missing = files.ToList();
        var left = new Allowance(allowance);
        for (long next = 0; left.Bytes > 0;)
        {
            stored.Position = next;
            using var blocks = new ByteScanner(arriving, MaximumFile, cancellation);
            if (NextBlock(blocks) is not { } block) return false;
            next += blocks.Consumed;
            using var program = new ByteScanner(new CallFilterStream(block), MaximumProgram, cancellation, left);
            if (!program.Fill(2) || !program.Buffered.StartsWith("MZ"u8) || NextBlock(program) is not { } contents) continue;
            program.Limit = allowance;
            using var decoded = new ByteScanner(contents, allowance, cancellation, left);
            if (Save(decoded, missing, destination, cancellation)) return true;
        }
        return false;
    }

    internal static Stream? OpenEntry(ByteScanner zip, ReadOnlySpan<byte> name)
    {
        for (; zip.Find("PK\u0003\u0004"u8); zip.Skip(4))
        {
            if (!zip.Fill(30)) return null;
            var encrypted = (zip.Buffered[6] & 1) != 0;
            var method = BinaryPrimitives.ReadUInt16LittleEndian(zip.Buffered[8..]);
            var nameEnd = 30 + BinaryPrimitives.ReadUInt16LittleEndian(zip.Buffered[26..]);
            var dataStart = nameEnd + BinaryPrimitives.ReadUInt16LittleEndian(zip.Buffered[28..]);
            if (encrypted || method is not 0 and not 8 || !zip.Fill(dataStart) || !zip.Buffered[30..nameEnd].EndsWith(name)) continue;
            zip.Skip(dataStart);
            return method == 0 ? zip : new DeflateStream(zip, CompressionMode.Decompress);
        }
        return null;
    }

    private static LzmaStream? NextBlock(ByteScanner installer)
    {
        while (installer.Find("zlb\u001a"u8))
        {
            if (!installer.Fill(9)) return null;
            var properties = installer.Buffered[4];
            var dictionary = BinaryPrimitives.ReadUInt32LittleEndian(installer.Buffered[5..]);
            installer.Skip(9);
            var block = LzmaStream.Open(installer, properties, dictionary);
            if (block is not null) return block;
        }
        return null;
    }

    internal static bool Save(ByteScanner contents, List<ScewinFile> missing, string destination, CancellationToken cancellation)
    {
        var header = new byte[HeaderLength];
        for (; missing.Count > 0 && contents.Find("MZ"u8) && contents.Fill(HeaderLength); contents.Skip(2))
        {
            contents.Buffered[..HeaderLength].CopyTo(header);
            CallFilterStream.Restore(header);
            var length = SignedLength(header);
            foreach (var file in missing.Where(file => file.Length == length).ToArray())
            {
                cancellation.ThrowIfCancellationRequested();
                if (!contents.Fill(file.Length)) break;
                var bytes = contents.Buffered[..file.Length].ToArray();
                CallFilterStream.Restore(bytes);
                if (!Convert.ToHexString(SHA256.HashData(bytes)).Equals(file.Hash, StringComparison.OrdinalIgnoreCase)) continue;
                File.WriteAllBytes(Path.Combine(destination, file.Name), bytes);
                missing.Remove(file);
            }
        }
        return missing.Count == 0;
    }

    private static long SignedLength(ReadOnlySpan<byte> header)
    {
        var start = BinaryPrimitives.ReadInt32LittleEndian(header[60..]);
        if (start < 64 || start > HeaderLength - 176 || !header[start..].StartsWith("PE\0\0"u8)) return 0;
        var directory = header[(start + 168)..];
        return (long)BinaryPrimitives.ReadUInt32LittleEndian(directory) + BinaryPrimitives.ReadUInt32LittleEndian(directory[4..]);
    }
}

internal sealed class Allowance(long bytes)
{
    public long Bytes { get; set; } = bytes;
}

internal sealed class ByteScanner(Stream source, long limit, CancellationToken cancellation, Allowance? shared = null) : ForwardStream
{
    private readonly Allowance _left = shared ?? new(limit);
    private readonly byte[] _buffer = new byte[2097152];
    private int _start;
    private int _end;
    private long _read;

    public long Limit { get; set; } = limit;
    public long Consumed => _read - (_end - _start);
    public ReadOnlySpan<byte> Buffered => _buffer.AsSpan(_start, _end - _start);

    public bool Fill(int count)
    {
        if (_buffer.Length - _start < count)
        {
            Buffered.CopyTo(_buffer);
            (_start, _end) = (0, _end - _start);
        }
        while (_end - _start < count)
        {
            cancellation.ThrowIfCancellationRequested();
            var room = (int)Math.Min(Math.Min(_buffer.Length - _end, 65536), Math.Min(Limit - _read, _left.Bytes));
            var read = room > 0 ? source.Read(_buffer, _end, room) : 0;
            if (read == 0 || (_left.Bytes -= read) < 0) return false;
            _end += read;
            _read += read;
        }
        return true;
    }

    public void Skip(int count) => _start += count;

    public bool Find(ReadOnlySpan<byte> pattern)
    {
        while (Fill(pattern.Length))
        {
            var found = Buffered.IndexOf(pattern);
            if (found >= 0)
            {
                _start += found;
                return true;
            }
            _start = _end - pattern.Length + 1;
        }
        return false;
    }

    public override int Read(Span<byte> destination)
    {
        if (destination.IsEmpty || !Fill(1)) return 0;
        var count = Math.Min(destination.Length, _end - _start);
        Buffered[..count].CopyTo(destination);
        _start += count;
        return count;
    }
}

internal sealed class StoringStream(Stream source, FileStream stored) : ForwardStream
{
    public override int Read(Span<byte> destination)
    {
        var read = stored.Read(destination);
        if (read > 0) return read;
        read = source.Read(destination);
        stored.Write(destination[..read]);
        return read;
    }
}

internal sealed class CallFilterStream(Stream source) : ForwardStream
{
    private const int BlockLength = 65536;
    private readonly byte[] _block = new byte[BlockLength];
    private int _start;
    private int _end;
    private int _offset;

    public static void Restore(Span<byte> program)
    {
        for (var offset = 0; offset < program.Length; offset += BlockLength)
            RestoreBlock(program.Slice(offset, Math.Min(BlockLength, program.Length - offset)), offset);
    }

    public override int Read(Span<byte> destination)
    {
        if (_start == _end)
        {
            _offset += _end;
            _start = 0;
            _end = source.ReadAtLeast(_block, BlockLength, throwOnEndOfStream: false);
            RestoreBlock(_block.AsSpan(0, _end), _offset);
        }
        var count = Math.Min(destination.Length, _end - _start);
        _block.AsSpan(_start, count).CopyTo(destination);
        _start += count;
        return count;
    }

    private static void RestoreBlock(Span<byte> block, int offset)
    {
        for (var i = 0; i < block.Length - 4;)
        {
            if (block[i++] is not (0xe8 or 0xe9)) continue;
            var address = block.Slice(i, 4);
            if (address[3] is 0 or 0xff)
            {
                var value = BinaryPrimitives.ReadInt32LittleEndian(address) - (offset + i + 4);
                if ((value & 0x800000) != 0) address[3] = (byte)~address[3];
                address[0] = (byte)value;
                address[1] = (byte)(value >> 8);
                address[2] = (byte)(value >> 16);
            }
            i += 4;
        }
    }
}
