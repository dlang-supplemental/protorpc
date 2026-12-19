/// Zero-copy Protobuf binary wire format reader and writer (`@safe @nogc pure nothrow`).
module protorpc.wire;

/// Standard Protocol Buffers wire types (3-bit tag suffix).
enum WireType : ubyte
{
    varint = 0,
    fixed64 = 1,
    lengthDelimited = 2,
    startGroup = 3,
    endGroup = 4,
    fixed32 = 5,
}

/// Wire encoding/decoding errors.
enum WireError : ubyte
{
    none = 0,
    unexpectedEof,
    varintOverflow,
    invalidTag,
    invalidWireType,
    lengthOverflow,
    recursionLimit,
    unmatchedEndGroup,
    bufferTooSmall,
}

/// Maximum nesting depth permitted for nested messages and groups (matches Google protobuf default).
enum uint maxRecursionDepth = 100;

/// Maximum valid Protobuf field number (`2^29 - 1`).
enum uint maxFieldNumber = 536_870_911u;

/// Reserved field number range per the Protobuf specification.
enum uint reservedFieldRangeStart = 19_000u;
enum uint reservedFieldRangeEnd = 19_999u;

/// ZigZag-encode a signed 32-bit integer into an unsigned 32-bit integer.
uint encodeZigZag32(int v) @safe @nogc pure nothrow
{
    return (cast(uint) v << 1) ^ cast(uint)(v >> 31);
}

/// ZigZag-decode an unsigned 32-bit integer back into a signed 32-bit integer.
int decodeZigZag32(uint v) @safe @nogc pure nothrow
{
    return cast(int)((v >> 1) ^ (0u - (v & 1u)));
}

/// ZigZag-encode a signed 64-bit integer into an unsigned 64-bit integer.
ulong encodeZigZag64(long v) @safe @nogc pure nothrow
{
    return (cast(ulong) v << 1) ^ cast(ulong)(v >> 63);
}

/// ZigZag-decode an unsigned 64-bit integer back into a signed 64-bit integer.
long decodeZigZag64(ulong v) @safe @nogc pure nothrow
{
    return cast(long)((v >> 1) ^ (0UL - (v & 1UL)));
}

/// Construct a field tag varint value from a field number and wire type.
ulong makeTag(uint fieldNumber, WireType wt) @safe @nogc pure nothrow
{
    return (cast(ulong) fieldNumber << 3) | cast(ulong)(wt & 0x07u);
}

/// Extract field number from a decoded tag value.
uint tagFieldNumber(ulong tag) @safe @nogc pure nothrow
{
    return cast(uint)(tag >> 3);
}

/// Extract wire type byte from a decoded tag value.
ubyte tagWireType(ulong tag) @safe @nogc pure nothrow
{
    return cast(ubyte)(tag & 0x07u);
}

/// Compute encoded byte length of a base-128 varint.
size_t varintSize(ulong value) @safe @nogc pure nothrow
{
    size_t n = 1;
    while (value >= 0x80UL)
    {
        value >>= 7;
        ++n;
    }
    return n;
}

private uint floatToBits(float v) @safe @nogc pure nothrow
{
    union U { float f; uint u; }
    U u;
    u.f = v;
    return u.u;
}

private float bitsToFloat(uint bits) @safe @nogc pure nothrow
{
    union U { float f; uint u; }
    U u;
    u.u = bits;
    return u.f;
}

private ulong doubleToBits(double v) @safe @nogc pure nothrow
{
    union U { double d; ulong u; }
    U u;
    u.d = v;
    return u.u;
}

private double bitsToDouble(ulong bits) @safe @nogc pure nothrow
{
    union U { double d; ulong u; }
    U u;
    u.u = bits;
    return u.d;
}

/// Fixed-capacity stack-allocated Protobuf wire writer (`@safe @nogc pure nothrow`).
struct StackWireWriter(size_t Capacity)
{
    ubyte[Capacity] buffer;
    size_t pos;

    void reset() @safe @nogc pure nothrow
    {
        pos = 0;
    }

    size_t length() const @safe @nogc pure nothrow
    {
        return pos;
    }

    size_t remaining() const @safe @nogc pure nothrow
    {
        return Capacity - pos;
    }

    const(ubyte)[] slice() const return @safe @nogc pure nothrow
    {
        return buffer[0 .. pos];
    }

    WireError writeRawByte(ubyte b) @safe @nogc pure nothrow
    {
        if (pos >= Capacity)
            return WireError.bufferTooSmall;
        buffer[pos++] = b;
        return WireError.none;
    }

    WireError writeRawBytes(const(ubyte)[] data) @safe @nogc pure nothrow
    {
        if (data.length > remaining())
            return WireError.bufferTooSmall;
        foreach (b; data)
            buffer[pos++] = b;
        return WireError.none;
    }

    WireError writeVarint(ulong value) @safe @nogc pure nothrow
    {
        while (value >= 0x80UL)
        {
            if (auto err = writeRawByte(cast(ubyte)((value & 0x7FUL) | 0x80UL)))
                return err;
            value >>= 7;
        }
        return writeRawByte(cast(ubyte)(value & 0x7FUL));
    }

    WireError writeTag(uint fieldNumber, WireType wt) @safe @nogc pure nothrow
    {
        if (fieldNumber == 0 || fieldNumber > maxFieldNumber)
            return WireError.invalidTag;
        return writeVarint(makeTag(fieldNumber, wt));
    }

    /// Writes signed int32 using canonical 10-byte sign extension when negative.
    WireError writeInt32(uint fieldNumber, int v) @safe @nogc pure nothrow
    {
        if (auto err = writeTag(fieldNumber, WireType.varint))
            return err;
        return writeVarint(cast(ulong) cast(long) v);
    }

    WireError writeInt64(uint fieldNumber, long v) @safe @nogc pure nothrow
    {
        if (auto err = writeTag(fieldNumber, WireType.varint))
            return err;
        return writeVarint(cast(ulong) v);
    }

    WireError writeUInt32(uint fieldNumber, uint v) @safe @nogc pure nothrow
    {
        if (auto err = writeTag(fieldNumber, WireType.varint))
            return err;
        return writeVarint(cast(ulong) v);
    }

    WireError writeUInt64(uint fieldNumber, ulong v) @safe @nogc pure nothrow
    {
        if (auto err = writeTag(fieldNumber, WireType.varint))
            return err;
        return writeVarint(v);
    }

    WireError writeSInt32(uint fieldNumber, int v) @safe @nogc pure nothrow
    {
        if (auto err = writeTag(fieldNumber, WireType.varint))
            return err;
        return writeVarint(cast(ulong) encodeZigZag32(v));
    }

    WireError writeSInt64(uint fieldNumber, long v) @safe @nogc pure nothrow
    {
        if (auto err = writeTag(fieldNumber, WireType.varint))
            return err;
        return writeVarint(encodeZigZag64(v));
    }

    WireError writeBool(uint fieldNumber, bool v) @safe @nogc pure nothrow
    {
        if (auto err = writeTag(fieldNumber, WireType.varint))
            return err;
        return writeRawByte(v ? 1 : 0);
    }

    WireError writeFixed32(uint fieldNumber, uint v) @safe @nogc pure nothrow
    {
        if (auto err = writeTag(fieldNumber, WireType.fixed32))
            return err;
        return writeRawFixed32(v);
    }

    WireError writeRawFixed32(uint v) @safe @nogc pure nothrow
    {
        if (remaining() < 4)
            return WireError.bufferTooSmall;
        buffer[pos++] = cast(ubyte)(v & 0xFFu);
        buffer[pos++] = cast(ubyte)((v >> 8) & 0xFFu);
        buffer[pos++] = cast(ubyte)((v >> 16) & 0xFFu);
        buffer[pos++] = cast(ubyte)((v >> 24) & 0xFFu);
        return WireError.none;
    }

    WireError writeFixed64(uint fieldNumber, ulong v) @safe @nogc pure nothrow
    {
        if (auto err = writeTag(fieldNumber, WireType.fixed64))
            return err;
        return writeRawFixed64(v);
    }

    WireError writeRawFixed64(ulong v) @safe @nogc pure nothrow
    {
        if (remaining() < 8)
            return WireError.bufferTooSmall;
        foreach (i; 0 .. 8)
            buffer[pos++] = cast(ubyte)((v >> (i * 8)) & 0xFFUL);
        return WireError.none;
    }

    WireError writeFloat(uint fieldNumber, float v) @safe @nogc pure nothrow
    {
        return writeFixed32(fieldNumber, floatToBits(v));
    }

    WireError writeDouble(uint fieldNumber, double v) @safe @nogc pure nothrow
    {
        return writeFixed64(fieldNumber, doubleToBits(v));
    }

    WireError writeBytes(uint fieldNumber, const(ubyte)[] data) @safe @nogc pure nothrow
    {
        if (auto err = writeTag(fieldNumber, WireType.lengthDelimited))
            return err;
        if (auto err = writeVarint(cast(ulong) data.length))
            return err;
        return writeRawBytes(data);
    }

    WireError writeString(uint fieldNumber, const(char)[] s) @safe @nogc pure nothrow
    {
        return writeBytes(fieldNumber, cast(const(ubyte)[]) s);
    }
}

/// Growable Protobuf wire writer backed by a D dynamic array (`@safe`).
struct DynamicWireWriter
{
    private ubyte[] buf;

    void reset() @safe pure nothrow
    {
        buf.length = 0;
    }

    size_t length() const @safe @nogc pure nothrow
    {
        return buf.length;
    }

    const(ubyte)[] bytes() const return @safe @nogc pure nothrow
    {
        return buf;
    }

    ubyte[] take() @safe pure nothrow
    {
        auto outBuf = buf;
        buf = null;
        return outBuf;
    }

    void writeRawByte(ubyte b) @safe pure nothrow
    {
        buf ~= b;
    }

    void writeRawBytes(const(ubyte)[] data) @safe pure nothrow
    {
        if (data.length)
            buf ~= data;
    }

    void writeVarint(ulong value) @safe pure nothrow
    {
        while (value >= 0x80UL)
        {
            buf ~= cast(ubyte)((value & 0x7FUL) | 0x80UL);
            value >>= 7;
        }
        buf ~= cast(ubyte)(value & 0x7FUL);
    }

    void writeTag(uint fieldNumber, WireType wt) @safe pure nothrow
    {
        writeVarint(makeTag(fieldNumber, wt));
    }

    /// Writes signed int32 using canonical 10-byte sign extension when negative.
    void writeInt32(uint fieldNumber, int v) @safe pure nothrow
    {
        writeTag(fieldNumber, WireType.varint);
        writeVarint(cast(ulong) cast(long) v);
    }

    void writeInt64(uint fieldNumber, long v) @safe pure nothrow
    {
        writeTag(fieldNumber, WireType.varint);
        writeVarint(cast(ulong) v);
    }

    void writeUInt32(uint fieldNumber, uint v) @safe pure nothrow
    {
        writeTag(fieldNumber, WireType.varint);
        writeVarint(cast(ulong) v);
    }

    void writeUInt64(uint fieldNumber, ulong v) @safe pure nothrow
    {
        writeTag(fieldNumber, WireType.varint);
        writeVarint(v);
    }

    void writeSInt32(uint fieldNumber, int v) @safe pure nothrow
    {
        writeTag(fieldNumber, WireType.varint);
        writeVarint(cast(ulong) encodeZigZag32(v));
    }

    void writeSInt64(uint fieldNumber, long v) @safe pure nothrow
    {
        writeTag(fieldNumber, WireType.varint);
        writeVarint(encodeZigZag64(v));
    }

    void writeBool(uint fieldNumber, bool v) @safe pure nothrow
    {
        writeTag(fieldNumber, WireType.varint);
        buf ~= v ? cast(ubyte) 1 : cast(ubyte) 0;
    }

    void writeRawFixed32(uint v) @safe pure nothrow
    {
        buf ~= cast(ubyte)(v & 0xFFu);
        buf ~= cast(ubyte)((v >> 8) & 0xFFu);
        buf ~= cast(ubyte)((v >> 16) & 0xFFu);
        buf ~= cast(ubyte)((v >> 24) & 0xFFu);
    }

    void writeFixed32(uint fieldNumber, uint v) @safe pure nothrow
    {
        writeTag(fieldNumber, WireType.fixed32);
        writeRawFixed32(v);
    }

    void writeRawFixed64(ulong v) @safe pure nothrow
    {
        foreach (i; 0 .. 8)
            buf ~= cast(ubyte)((v >> (i * 8)) & 0xFFUL);
    }

    void writeFixed64(uint fieldNumber, ulong v) @safe pure nothrow
    {
        writeTag(fieldNumber, WireType.fixed64);
        writeRawFixed64(v);
    }

    void writeFloat(uint fieldNumber, float v) @safe pure nothrow
    {
        writeFixed32(fieldNumber, floatToBits(v));
    }

    void writeDouble(uint fieldNumber, double v) @safe pure nothrow
    {
        writeFixed64(fieldNumber, doubleToBits(v));
    }

    void writeBytes(uint fieldNumber, const(ubyte)[] data) @safe pure nothrow
    {
        writeTag(fieldNumber, WireType.lengthDelimited);
        writeVarint(cast(ulong) data.length);
        writeRawBytes(data);
    }

    void writeString(uint fieldNumber, const(char)[] s) @safe pure nothrow
    {
        writeBytes(fieldNumber, cast(const(ubyte)[]) s);
    }

    void writeMessage(uint fieldNumber, const(ubyte)[] nested) @safe pure nothrow
    {
        writeBytes(fieldNumber, nested);
    }
}

/// Zero-copy Protobuf binary wire format reader (`@safe @nogc pure nothrow`).
struct WireReader
{
    const(ubyte)[] data;
    size_t pos;

    this(const(ubyte)[] input) @safe @nogc pure nothrow
    {
        data = input;
        pos = 0;
    }

    bool empty() const @safe @nogc pure nothrow
    {
        return pos >= data.length;
    }

    size_t remaining() const @safe @nogc pure nothrow
    {
        return pos < data.length ? data.length - pos : 0;
    }

    WireError readVarint64(out ulong value) @safe @nogc pure nothrow
    {
        ulong result = 0;
        uint shift = 0;
        foreach (i; 0 .. 10)
        {
            if (pos >= data.length)
                return WireError.unexpectedEof;
            const ubyte b = data[pos++];
            if (i == 9 && b > 1)
                return WireError.varintOverflow;
            result |= cast(ulong)(b & 0x7Fu) << shift;
            if ((b & 0x80u) == 0)
            {
                value = result;
                return WireError.none;
            }
            shift += 7;
        }
        return WireError.varintOverflow;
    }

    WireError readVarint32(out uint value) @safe @nogc pure nothrow
    {
        ulong raw;
        if (auto err = readVarint64(raw))
            return err;
        value = cast(uint) raw;
        return WireError.none;
    }

    WireError readTag(out uint fieldNumber, out WireType wireType) @safe @nogc pure nothrow
    {
        ulong tag;
        if (auto err = readVarint64(tag))
            return err;
        if (tag == 0 || (tag >> 3) > maxFieldNumber)
            return WireError.invalidTag;
        const ubyte wt = tagWireType(tag);
        if (wt > WireType.fixed32)
            return WireError.invalidWireType;
        fieldNumber = tagFieldNumber(tag);
        wireType = cast(WireType) wt;
        return WireError.none;
    }

    WireError readInt32(out int value) @safe @nogc pure nothrow
    {
        ulong raw;
        if (auto err = readVarint64(raw))
            return err;
        value = cast(int) raw;
        return WireError.none;
    }

    WireError readInt64(out long value) @safe @nogc pure nothrow
    {
        ulong raw;
        if (auto err = readVarint64(raw))
            return err;
        value = cast(long) raw;
        return WireError.none;
    }

    WireError readSInt32(out int value) @safe @nogc pure nothrow
    {
        ulong raw;
        if (auto err = readVarint64(raw))
            return err;
        value = decodeZigZag32(cast(uint) raw);
        return WireError.none;
    }

    WireError readSInt64(out long value) @safe @nogc pure nothrow
    {
        ulong raw;
        if (auto err = readVarint64(raw))
            return err;
        value = decodeZigZag64(raw);
        return WireError.none;
    }

    WireError readBool(out bool value) @safe @nogc pure nothrow
    {
        ulong raw;
        if (auto err = readVarint64(raw))
            return err;
        value = raw != 0;
        return WireError.none;
    }

    WireError readFixed32(out uint value) @safe @nogc pure nothrow
    {
        if (remaining() < 4)
            return WireError.unexpectedEof;
        value = cast(uint) data[pos]
            | (cast(uint) data[pos + 1] << 8)
            | (cast(uint) data[pos + 2] << 16)
            | (cast(uint) data[pos + 3] << 24);
        pos += 4;
        return WireError.none;
    }

    WireError readFixed64(out ulong value) @safe @nogc pure nothrow
    {
        if (remaining() < 8)
            return WireError.unexpectedEof;
        ulong v = 0;
        foreach (i; 0 .. 8)
            v |= cast(ulong) data[pos + i] << (i * 8);
        pos += 8;
        value = v;
        return WireError.none;
    }

    WireError readFloat(out float value) @safe @nogc pure nothrow
    {
        uint bits;
        if (auto err = readFixed32(bits))
            return err;
        value = bitsToFloat(bits);
        return WireError.none;
    }

    WireError readDouble(out double value) @safe @nogc pure nothrow
    {
        ulong bits;
        if (auto err = readFixed64(bits))
            return err;
        value = bitsToDouble(bits);
        return WireError.none;
    }

    WireError readBytes(out const(ubyte)[] slice) @safe @nogc pure nothrow
    {
        ulong len;
        if (auto err = readVarint64(len))
            return err;
        if (len > cast(ulong) remaining())
            return WireError.lengthOverflow;
        const size_t n = cast(size_t) len;
        slice = data[pos .. pos + n];
        pos += n;
        return WireError.none;
    }

    WireError readString(out const(char)[] slice) @safe @nogc pure nothrow
    {
        const(ubyte)[] raw;
        if (auto err = readBytes(raw))
            return err;
        slice = cast(const(char)[]) raw;
        return WireError.none;
    }

    /// Skip an unknown field cleanly, including nested `startGroup`/`endGroup` pairs.
    WireError skipField(WireType wt, uint depth = 0, uint expectedGroupField = 0) @safe @nogc pure nothrow
    {
        if (depth > maxRecursionDepth)
            return WireError.recursionLimit;
        final switch (wt)
        {
        case WireType.varint:
            ulong dummy;
            return readVarint64(dummy);
        case WireType.fixed64:
            if (remaining() < 8)
                return WireError.unexpectedEof;
            pos += 8;
            return WireError.none;
        case WireType.lengthDelimited:
            const(ubyte)[] dummy;
            return readBytes(dummy);
        case WireType.fixed32:
            if (remaining() < 4)
                return WireError.unexpectedEof;
            pos += 4;
            return WireError.none;
        case WireType.endGroup:
            return WireError.unmatchedEndGroup;
        case WireType.startGroup:
            while (!empty)
            {
                uint fn;
                WireType innerWt;
                if (auto err = readTag(fn, innerWt))
                    return err;
                if (innerWt == WireType.endGroup)
                {
                    if (expectedGroupField != 0 && fn != expectedGroupField)
                        return WireError.unmatchedEndGroup;
                    return WireError.none;
                }
                if (auto err = skipField(innerWt, depth + 1, fn))
                    return err;
            }
            return WireError.unexpectedEof;
        }
    }
}

@safe @nogc pure nothrow unittest
{
    assert(encodeZigZag32(0) == 0);
    assert(encodeZigZag32(-1) == 1);
    assert(encodeZigZag32(1) == 2);
    assert(encodeZigZag32(-2) == 3);
    assert(encodeZigZag32(int.max) == 0xFFFF_FFFEu);
    assert(encodeZigZag32(int.min) == 0xFFFF_FFFFu);
    assert(decodeZigZag32(0xFFFF_FFFFu) == int.min);
    assert(decodeZigZag64(encodeZigZag64(long.min)) == long.min);

    StackWireWriter!64 w;
    assert(w.writeInt32(1, -1) == WireError.none);
    // Tag (1 byte) + canonical 10-byte sign-extended negative int32 = 11 bytes.
    assert(w.length == 11);
    auto r = WireReader(w.slice());
    uint fn;
    WireType wt;
    assert(r.readTag(fn, wt) == WireError.none);
    assert(fn == 1 && wt == WireType.varint);
    int outV;
    assert(r.readInt32(outV) == WireError.none);
    assert(outV == -1);
    assert(r.empty);
}
