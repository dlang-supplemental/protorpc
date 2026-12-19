/// CTFE-validated Protobuf struct codec (`proto3` semantics with packed repeated support).
module protorpc.codec;

import protorpc.wire;
import std.conv : to;
import std.traits : getUDAs, hasUDA, isArray, isDynamicArray, isFloatingPoint, isIntegral, isSigned, isSomeString, Unqual;

/// Optional wire-encoding override for `@protoField`.
enum WireHint : ubyte
{
    auto_ = 0,
    sint,
    fixed,
    unpacked,
}

/// Attach to struct fields to declare their Protobuf field number and optional wire hint.
struct protoField
{
    uint number;
    WireHint hint = WireHint.auto_;
}

private template hasProtoField(alias member)
{
    enum bool hasProtoField = findProtoField!member().number != 0;
}

private protoField findProtoField(alias member)()
{
    static foreach (attr; __traits(getAttributes, member))
    {
        static if (is(typeof(attr) == protoField))
            return attr;
    }
    return protoField(0, WireHint.auto_);
}

private template BaseElementType(T)
{
    static if (isRepeatedField!T)
        alias BaseElementType = typeof(T.init[0]);
    else
        alias BaseElementType = T;
}

private template isRepeatedField(T)
{
    alias UT = Unqual!T;
    enum bool isRepeatedField = isDynamicArray!UT && !isSomeString!UT && !isBytesField!UT;
}

private template isBytesField(T)
{
    alias UT = Unqual!T;
    enum bool isBytesField = is(UT == ubyte[]) || is(UT == const(ubyte)[]) || is(UT == immutable(ubyte)[]);
}

private template isPackableScalar(E)
{
    enum bool isPackableScalar = is(E == bool) || is(E == enum) || isIntegral!E || isFloatingPoint!E;
}

/// CTFE validator returning `""` if `T` is a valid Protobuf message schema, else an error description.
string validateProtoSchema(T)(string[] visiting = null)
{
    static if (!is(T == struct))
        return T.stringof ~ " must be a struct";
    else
    {
        foreach (v; visiting)
            if (v == T.mangleof)
                return "";
        visiting ~= T.mangleof;

        uint[] seen;
        static foreach (i, _; T.tupleof)
        {{
            enum name = __traits(identifier, T.tupleof[i]);
            static if (hasUDA!(T.tupleof[i], protoField))
            {
                enum pf = getUDAs!(T.tupleof[i], protoField)[0];
                if (pf.number < 1 || pf.number > maxFieldNumber)
                    return T.stringof ~ "." ~ name ~ ": invalid field number (must be 1..536870911)";
                if (pf.number >= reservedFieldRangeStart && pf.number <= reservedFieldRangeEnd)
                    return T.stringof ~ "." ~ name ~ ": field number in reserved range 19000..19999";
                foreach (prev; seen)
                    if (prev == pf.number)
                        return T.stringof ~ "." ~ name ~ ": duplicate field number";
                seen ~= pf.number;

                alias FT = typeof(T.tupleof[i]);
                alias E = BaseElementType!FT;

                if (pf.hint == WireHint.sint)
                {
                    static if (!(is(E == int) || is(E == long)))
                        return T.stringof ~ "." ~ name ~ ": WireHint.sint requires int/long (or array thereof)";
                }
                if (pf.hint == WireHint.fixed)
                {
                    static if (!(is(E == int) || is(E == uint) || is(E == long) || is(E == ulong)))
                        return T.stringof ~ "." ~ name ~ ": WireHint.fixed requires 32-bit or 64-bit integer (or array thereof)";
                }
                static if (is(E == struct))
                {
                    if (!__ctfe || !_alreadyVisiting(visiting, E.mangleof))
                    {
                        const nestedErr = validateProtoSchema!E(visiting);
                        if (nestedErr.length)
                            return nestedErr;
                    }
                }
            }
        }}
        return "";
    }
}

private bool _alreadyVisiting(const(string)[] list, string target) @safe @nogc pure nothrow
{
    foreach (item; list)
        if (item == target)
            return true;
    return false;
}

/// Mix into a message struct to enforce its Protobuf schema at compile time.
/// Uses local imports inside CTFE lambdas so selective imports work without polluting `T`.
mixin template AssertValidProtoSchema(T)
{
    static assert(() {
        import protorpc.codec : validateProtoSchema;
        return validateProtoSchema!T();
    }() == "", "Invalid Protobuf schema: " ~ () {
        import protorpc.codec : validateProtoSchema;
        return validateProtoSchema!T();
    }());
}

private void encodeScalarValue(E, WireHint hint)(ref DynamicWireWriter w, uint fieldNumber, const E v, bool omitDefault) @safe
{
    static if (is(E == bool))
    {
        if (omitDefault && !v) return;
        w.writeBool(fieldNumber, v);
    }
    else static if (is(E == enum))
    {
        const long iv = cast(long) v;
        if (omitDefault && iv == 0) return;
        w.writeInt32(fieldNumber, cast(int) iv);
    }
    else static if (is(E == int))
    {
        if (omitDefault && v == 0) return;
        static if (hint == WireHint.sint)
            w.writeSInt32(fieldNumber, v);
        else static if (hint == WireHint.fixed)
            w.writeFixed32(fieldNumber, cast(uint) v);
        else
            w.writeInt32(fieldNumber, v);
    }
    else static if (is(E == uint))
    {
        if (omitDefault && v == 0) return;
        static if (hint == WireHint.fixed)
            w.writeFixed32(fieldNumber, v);
        else
            w.writeUInt32(fieldNumber, v);
    }
    else static if (is(E == long))
    {
        if (omitDefault && v == 0) return;
        static if (hint == WireHint.sint)
            w.writeSInt64(fieldNumber, v);
        else static if (hint == WireHint.fixed)
            w.writeFixed64(fieldNumber, cast(ulong) v);
        else
            w.writeInt64(fieldNumber, v);
    }
    else static if (is(E == ulong))
    {
        if (omitDefault && v == 0) return;
        static if (hint == WireHint.fixed)
            w.writeFixed64(fieldNumber, v);
        else
            w.writeUInt64(fieldNumber, v);
    }
    else static if (is(E == float))
    {
        if (omitDefault && v == 0.0f && !isNegZeroFloat(v)) return;
        w.writeFloat(fieldNumber, v);
    }
    else static if (is(E == double))
    {
        if (omitDefault && v == 0.0 && !isNegZeroDouble(v)) return;
        w.writeDouble(fieldNumber, v);
    }
    else static if (isSomeString!E)
    {
        if (omitDefault && v.length == 0) return;
        w.writeString(fieldNumber, v);
    }
    else static if (isBytesField!E)
    {
        if (omitDefault && v.length == 0) return;
        w.writeBytes(fieldNumber, v);
    }
    else static if (is(E == struct))
    {
        auto nested = encodeMessage(v);
        if (omitDefault && nested.length == 0) return;
        w.writeMessage(fieldNumber, nested);
    }
    else
    {
        static assert(0, "Unsupported protobuf field type: " ~ E.stringof);
    }
}

private bool isNegZeroFloat(float v) @safe @nogc pure nothrow
{
    union U { float f; uint u; }
    U u; u.f = v;
    return u.u == 0x8000_0000u;
}

private bool isNegZeroDouble(double v) @safe @nogc pure nothrow
{
    union U { double d; ulong u; }
    U u; u.d = v;
    return u.u == 0x8000_0000_0000_0000UL;
}

private void encodePackedScalar(E, WireHint hint)(ref DynamicWireWriter w, const E v) @safe
{
    static if (is(E == bool))
        w.writeRawByte(v ? 1 : 0);
    else static if (is(E == enum))
        w.writeVarint(cast(ulong) cast(long) cast(int) v);
    else static if (is(E == int))
    {
        static if (hint == WireHint.sint)
            w.writeVarint(cast(ulong) encodeZigZag32(v));
        else static if (hint == WireHint.fixed)
            w.writeRawFixed32(cast(uint) v);
        else
            w.writeVarint(cast(ulong) cast(long) v);
    }
    else static if (is(E == uint))
    {
        static if (hint == WireHint.fixed)
            w.writeRawFixed32(v);
        else
            w.writeVarint(cast(ulong) v);
    }
    else static if (is(E == long))
    {
        static if (hint == WireHint.sint)
            w.writeVarint(encodeZigZag64(v));
        else static if (hint == WireHint.fixed)
            w.writeRawFixed64(cast(ulong) v);
        else
            w.writeVarint(cast(ulong) v);
    }
    else static if (is(E == ulong))
    {
        static if (hint == WireHint.fixed)
            w.writeRawFixed64(v);
        else
            w.writeVarint(v);
    }
    else static if (is(E == float))
    {
        union U { float f; uint u; }
        U u; u.f = v;
        w.writeRawFixed32(u.u);
    }
    else static if (is(E == double))
    {
        union U { double d; ulong u; }
        U u; u.d = v;
        w.writeRawFixed64(u.u);
    }
}

/// Encode a `@protoField`-annotated struct into Protobuf wire bytes.
ubyte[] encodeMessage(T)(const ref T msg) @safe
{
    static assert(validateProtoSchema!T() == "", "Invalid Protobuf schema: " ~ validateProtoSchema!T());
    DynamicWireWriter w;
    static foreach (i, _; T.tupleof)
    {{
        static if (hasUDA!(T.tupleof[i], protoField))
        {
            enum pf = getUDAs!(T.tupleof[i], protoField)[0];
            alias FT = typeof(T.tupleof[i]);
            const val = msg.tupleof[i];
            static if (isRepeatedField!FT)
            {
                alias E = BaseElementType!FT;
                if (val.length > 0)
                {
                    static if (isPackableScalar!E && pf.hint != WireHint.unpacked)
                    {
                        DynamicWireWriter packed;
                        foreach (item; val)
                            encodePackedScalar!(E, pf.hint)(packed, item);
                        w.writeBytes(pf.number, packed.bytes());
                    }
                    else
                    {
                        foreach (item; val)
                            encodeScalarValue!(E, pf.hint)(w, pf.number, item, false);
                    }
                }
            }
            else
            {
                encodeScalarValue!(Unqual!FT, pf.hint)(w, pf.number, val, true);
            }
        }
    }}
    return w.take();
}

private WireError decodeScalarValue(E, WireHint hint)(ref WireReader r, WireType wt, out E value, uint depth) @safe
{
    static if (is(E == bool))
    {
        if (wt != WireType.varint) return WireError.invalidWireType;
        return r.readBool(value);
    }
    else static if (is(E == enum))
    {
        if (wt != WireType.varint) return WireError.invalidWireType;
        int iv;
        if (auto err = r.readInt32(iv)) return err;
        value = cast(E) iv;
        return WireError.none;
    }
    else static if (is(E == int))
    {
        static if (hint == WireHint.sint)
        {
            if (wt != WireType.varint) return WireError.invalidWireType;
            return r.readSInt32(value);
        }
        else static if (hint == WireHint.fixed)
        {
            if (wt != WireType.fixed32) return WireError.invalidWireType;
            uint u;
            if (auto err = r.readFixed32(u)) return err;
            value = cast(int) u;
            return WireError.none;
        }
        else
        {
            if (wt != WireType.varint) return WireError.invalidWireType;
            return r.readInt32(value);
        }
    }
    else static if (is(E == uint))
    {
        static if (hint == WireHint.fixed)
        {
            if (wt != WireType.fixed32) return WireError.invalidWireType;
            return r.readFixed32(value);
        }
        else
        {
            if (wt != WireType.varint) return WireError.invalidWireType;
            return r.readVarint32(value);
        }
    }
    else static if (is(E == long))
    {
        static if (hint == WireHint.sint)
        {
            if (wt != WireType.varint) return WireError.invalidWireType;
            return r.readSInt64(value);
        }
        else static if (hint == WireHint.fixed)
        {
            if (wt != WireType.fixed64) return WireError.invalidWireType;
            ulong u;
            if (auto err = r.readFixed64(u)) return err;
            value = cast(long) u;
            return WireError.none;
        }
        else
        {
            if (wt != WireType.varint) return WireError.invalidWireType;
            return r.readInt64(value);
        }
    }
    else static if (is(E == ulong))
    {
        static if (hint == WireHint.fixed)
        {
            if (wt != WireType.fixed64) return WireError.invalidWireType;
            return r.readFixed64(value);
        }
        else
        {
            if (wt != WireType.varint) return WireError.invalidWireType;
            return r.readVarint64(value);
        }
    }
    else static if (is(E == float))
    {
        if (wt != WireType.fixed32) return WireError.invalidWireType;
        return r.readFloat(value);
    }
    else static if (is(E == double))
    {
        if (wt != WireType.fixed64) return WireError.invalidWireType;
        return r.readDouble(value);
    }
    else static if (isSomeString!E)
    {
        if (wt != WireType.lengthDelimited) return WireError.invalidWireType;
        const(char)[] s;
        if (auto err = r.readString(s)) return err;
        value = s.idup;
        return WireError.none;
    }
    else static if (isBytesField!E)
    {
        if (wt != WireType.lengthDelimited) return WireError.invalidWireType;
        const(ubyte)[] b;
        if (auto err = r.readBytes(b)) return err;
        value = b.dup;
        return WireError.none;
    }
    else static if (is(E == struct))
    {
        if (wt != WireType.lengthDelimited) return WireError.invalidWireType;
        const(ubyte)[] sub;
        if (auto err = r.readBytes(sub)) return err;
        return decodeMessage!E(sub, value, depth + 1);
    }
    else
    {
        static assert(0, "Unsupported protobuf field type: " ~ E.stringof);
    }
}

/// Decode Protobuf wire bytes into a `@protoField`-annotated struct (`proto3` semantics).
/// Accepts both packed and unpacked encodings for repeated scalar fields, merges repeated fields,
/// applies last-value-wins on scalar fields, and skips unknown fields safely.
WireError decodeMessage(T)(const(ubyte)[] data, out T msg, uint depth = 0) @safe
{
    static assert(validateProtoSchema!T() == "", "Invalid Protobuf schema: " ~ validateProtoSchema!T());
    if (depth > maxRecursionDepth)
        return WireError.recursionLimit;

    auto r = WireReader(data);
    while (!r.empty)
    {
        uint fn;
        WireType wt;
        if (auto err = r.readTag(fn, wt))
            return err;

        bool matched = false;
        WireError fieldErr = WireError.none;

        static foreach (i, _; T.tupleof)
        {{
            static if (hasUDA!(T.tupleof[i], protoField))
            {
                enum pf = getUDAs!(T.tupleof[i], protoField)[0];
                if (!matched && fn == pf.number)
                {
                    matched = true;
                    alias FT = typeof(T.tupleof[i]);
                    static if (isRepeatedField!FT)
                    {
                        alias E = BaseElementType!FT;
                        static if (isPackableScalar!E)
                        {
                            if (wt == WireType.lengthDelimited)
                            {
                                const(ubyte)[] packed;
                                if (auto err = r.readBytes(packed))
                                {
                                    fieldErr = err;
                                }
                                else
                                {
                                    auto pr = WireReader(packed);
                                    while (!pr.empty)
                                    {
                                        WireType elemWt;
                                        static if (is(E == float) || ((is(E == int) || is(E == uint)) && pf.hint == WireHint.fixed))
                                            elemWt = WireType.fixed32;
                                        else static if (is(E == double) || ((is(E == long) || is(E == ulong)) && pf.hint == WireHint.fixed))
                                            elemWt = WireType.fixed64;
                                        else
                                            elemWt = WireType.varint;
                                        E item;
                                        if (auto err = decodeScalarValue!(E, pf.hint)(pr, elemWt, item, depth))
                                        {
                                            fieldErr = err;
                                            break;
                                        }
                                        msg.tupleof[i] ~= item;
                                    }
                                }
                            }
                            else
                            {
                                E item;
                                if (auto err = decodeScalarValue!(E, pf.hint)(r, wt, item, depth))
                                    fieldErr = err;
                                else
                                    msg.tupleof[i] ~= item;
                            }
                        }
                        else
                        {
                            E item;
                            if (auto err = decodeScalarValue!(E, pf.hint)(r, wt, item, depth))
                                fieldErr = err;
                            else
                                msg.tupleof[i] ~= item;
                        }
                    }
                    else static if (is(FT == struct))
                    {
                        // Protobuf merges repeated occurrences of the same submessage field.
                        if (wt != WireType.lengthDelimited)
                            fieldErr = WireError.invalidWireType;
                        else
                        {
                            const(ubyte)[] sub;
                            if (auto err = r.readBytes(sub))
                                fieldErr = err;
                            else
                                fieldErr = mergeMessage!FT(sub, msg.tupleof[i], depth + 1);
                        }
                    }
                    else
                    {
                        FT val;
                        if (auto err = decodeScalarValue!(FT, pf.hint)(r, wt, val, depth))
                            fieldErr = err;
                        else
                            msg.tupleof[i] = val;
                    }
                }
            }
        }}

        if (fieldErr != WireError.none)
            return fieldErr;
        if (!matched)
        {
            if (auto err = r.skipField(wt, depth, fn))
                return err;
        }
    }
    return WireError.none;
}

/// Merge Protobuf wire bytes into an existing struct instance (submessage merge semantics).
WireError mergeMessage(T)(const(ubyte)[] data, ref T msg, uint depth = 0) @safe
{
    static assert(validateProtoSchema!T() == "", "Invalid Protobuf schema: " ~ validateProtoSchema!T());
    if (depth > maxRecursionDepth)
        return WireError.recursionLimit;

    T decoded;
    if (auto err = decodeMessage!T(data, decoded, depth))
        return err;

    // Copy decoded fields onto msg while appending repeated fields.
    static foreach (i, _; T.tupleof)
    {{
        static if (hasUDA!(T.tupleof[i], protoField))
        {
            alias FT = typeof(T.tupleof[i]);
            static if (isRepeatedField!FT)
                msg.tupleof[i] ~= decoded.tupleof[i];
            else static if (is(FT == bool) || is(FT == enum) || isIntegral!FT || isFloatingPoint!FT)
            {
                if (decoded.tupleof[i] != FT.init)
                    msg.tupleof[i] = decoded.tupleof[i];
            }
            else static if (isSomeString!FT || isBytesField!FT)
            {
                if (decoded.tupleof[i].length > 0)
                    msg.tupleof[i] = decoded.tupleof[i];
            }
            else static if (is(FT == struct))
            {
                msg.tupleof[i] = decoded.tupleof[i];
            }
        }
    }}
    return WireError.none;
}
