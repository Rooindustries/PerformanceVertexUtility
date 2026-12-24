#nullable enable
namespace RooIndustries.Optimizer;

internal abstract class ForwardStream : Stream
{
    public override bool CanRead => true;
    public override bool CanSeek => false;
    public override bool CanWrite => false;
    public override long Length => throw new NotSupportedException();
    public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }
    public abstract override int Read(Span<byte> destination);
    public override int Read(byte[] buffer, int offset, int count) => Read(buffer.AsSpan(offset, count));
    public override void Flush() { }
    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
    public override void SetLength(long value) => throw new NotSupportedException();
    public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();
}

internal sealed class LzmaStream : ForwardStream
{
    private const int MaximumDictionary = 67108864;
    private const int IsMatch = 0;
    private const int IsRepeat = 192;
    private const int IsRepeat0 = 204;
    private const int IsRepeat1 = 216;
    private const int IsRepeat2 = 228;
    private const int IsRepeat0Long = 240;
    private const int DistanceSlot = 432;
    private const int DistanceSpecial = 688;
    private const int DistanceAlign = 816;
    private const int MatchLength = 832;
    private const int RepeatLength = 1346;
    private const int Literal = 1860;

    private readonly Stream _input;
    private readonly byte[] _buffer = new byte[65536];
    private readonly byte[] _window;
    private readonly ushort[] _odds;
    private readonly int _literalContext;
    private readonly int _literalPositionMask;
    private readonly int _positionMask;
    private int _bufferStart;
    private int _bufferEnd;
    private int _windowPosition;
    private long _written;
    private uint _range = uint.MaxValue;
    private uint _code;
    private uint _repeat0;
    private uint _repeat1;
    private uint _repeat2;
    private uint _repeat3;
    private int _state;
    private int _copy;
    private bool _started;
    private bool _ended;

    private LzmaStream(Stream input, int properties, int dictionary)
    {
        _input = input;
        _literalContext = properties % 9;
        var literalPosition = properties / 9 % 5;
        _literalPositionMask = (1 << literalPosition) - 1;
        _positionMask = (1 << properties / 45) - 1;
        _window = new byte[Math.Max(dictionary, 4096)];
        _odds = new ushort[Literal + (0x300 << _literalContext + literalPosition)];
        Array.Fill(_odds, (ushort)1024);
    }

    public static LzmaStream? Open(Stream input, int properties, uint dictionary) =>
        properties < 225 && dictionary is > 0 and <= MaximumDictionary ? new(input, properties, (int)dictionary) : null;

    public override int Read(Span<byte> destination)
    {
        if (!_started) Start();
        var count = 0;
        while (count < destination.Length)
        {
            if (_copy == 0)
            {
                if (_ended) break;
                var literal = Next();
                if (_ended || literal < 0 && (_repeat0 >= _window.Length || _repeat0 >= _written))
                {
                    _copy = 0;
                    _ended = true;
                    break;
                }
                if (literal >= 0)
                {
                    destination[count++] = Put((byte)literal);
                    continue;
                }
            }
            for (; _copy > 0 && count < destination.Length; _copy--) destination[count++] = Put(Previous(_repeat0));
        }
        return count;
    }

    private void Start()
    {
        _started = true;
        if (NextByte() != 0) _ended = true;
        for (var i = 0; i < 4; i++) _code = _code << 8 | NextByte();
    }

    private byte Put(byte value)
    {
        _window[_windowPosition] = value;
        if (++_windowPosition == _window.Length) _windowPosition = 0;
        _written++;
        return value;
    }

    private byte Previous(uint distance)
    {
        var position = _windowPosition - 1 - (int)distance;
        return _window[position < 0 ? position + _window.Length : position];
    }

    private int Next()
    {
        var position = (int)_written & _positionMask;
        if (Bit(IsMatch + (_state << 4) + position) == 0)
        {
            var literal = ReadLiteral();
            _state = _state < 4 ? 0 : _state < 10 ? _state - 3 : _state - 6;
            return literal;
        }
        if (Bit(IsRepeat + _state) == 0)
        {
            (_repeat3, _repeat2, _repeat1) = (_repeat2, _repeat1, _repeat0);
            _copy = ReadLength(MatchLength, position);
            _repeat0 = ReadDistance(_copy - 2);
            _state = _state < 7 ? 7 : 10;
            return -1;
        }
        if (Bit(IsRepeat0 + _state) == 0)
        {
            if (Bit(IsRepeat0Long + (_state << 4) + position) == 0)
            {
                _copy = 1;
                _state = _state < 7 ? 9 : 11;
                return -1;
            }
        }
        else if (Bit(IsRepeat1 + _state) == 0)
            (_repeat1, _repeat0) = (_repeat0, _repeat1);
        else if (Bit(IsRepeat2 + _state) == 0)
            (_repeat2, _repeat1, _repeat0) = (_repeat1, _repeat0, _repeat2);
        else
            (_repeat3, _repeat2, _repeat1, _repeat0) = (_repeat2, _repeat1, _repeat0, _repeat3);
        _copy = ReadLength(RepeatLength, position);
        _state = _state < 7 ? 8 : 11;
        return -1;
    }

    private int ReadLiteral()
    {
        var previous = _written == 0 ? 0 : Previous(0);
        var context = (((int)_written & _literalPositionMask) << _literalContext) + (previous >> 8 - _literalContext);
        var odds = Literal + 0x300 * context;
        var symbol = 1;
        if (_state >= 7 && _repeat0 < _window.Length)
        {
            int match = Previous(_repeat0);
            while (symbol < 0x100)
            {
                var expected = match >> 7 & 1;
                match <<= 1;
                var bit = Bit(odds + (1 + expected << 8) + symbol);
                symbol = symbol << 1 | bit;
                if (bit != expected) break;
            }
        }
        while (symbol < 0x100) symbol = symbol << 1 | Bit(odds + symbol);
        return symbol & 0xff;
    }

    private int ReadLength(int odds, int position)
    {
        if (Bit(odds) == 0) return 2 + Tree(odds + 2 + (position << 3), 3);
        if (Bit(odds + 1) == 0) return 10 + Tree(odds + 130 + (position << 3), 3);
        return 18 + Tree(odds + 258, 8);
    }

    private uint ReadDistance(int length)
    {
        var slot = Tree(DistanceSlot + (Math.Min(length, 3) << 6), 6);
        if (slot < 4) return (uint)slot;
        var bits = (slot >> 1) - 1;
        var distance = (uint)(2 | slot & 1) << bits;
        if (slot < 14) return distance + ReverseTree(DistanceSpecial + (int)distance - slot, bits);
        uint direct = 0;
        for (var i = bits - 4; i > 0; i--)
        {
            _range >>= 1;
            var bit = _code >= _range ? 1u : 0;
            if (bit != 0) _code -= _range;
            Normalize();
            direct = direct << 1 | bit;
        }
        return distance + (direct << 4) + ReverseTree(DistanceAlign, 4);
    }

    private int Tree(int odds, int bits)
    {
        var symbol = 1;
        for (var i = 0; i < bits; i++) symbol = symbol << 1 | Bit(odds + symbol);
        return symbol - (1 << bits);
    }

    private uint ReverseTree(int odds, int bits)
    {
        var symbol = 1;
        uint value = 0;
        for (var i = 0; i < bits; i++)
        {
            var bit = Bit(odds + symbol);
            symbol = symbol << 1 | bit;
            value |= (uint)bit << i;
        }
        return value;
    }

    private int Bit(int index)
    {
        ref var odds = ref _odds[index];
        var bound = (_range >> 11) * odds;
        int bit;
        if (_code < bound)
        {
            _range = bound;
            odds += (ushort)(2048 - odds >> 5);
            bit = 0;
        }
        else
        {
            _range -= bound;
            _code -= bound;
            odds -= (ushort)(odds >> 5);
            bit = 1;
        }
        Normalize();
        return bit;
    }

    private void Normalize()
    {
        if (_range >= 1 << 24) return;
        _range <<= 8;
        _code = _code << 8 | NextByte();
    }

    private byte NextByte()
    {
        if (_bufferStart == _bufferEnd)
        {
            _bufferStart = 0;
            _bufferEnd = _ended ? 0 : _input.Read(_buffer, 0, _buffer.Length);
            if (_bufferEnd == 0)
            {
                _ended = true;
                return 0;
            }
        }
        return _buffer[_bufferStart++];
    }
}
