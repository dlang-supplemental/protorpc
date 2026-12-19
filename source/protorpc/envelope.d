/// Transport-agnostic length-prefixed Protobuf RPC envelope, canonical gRPC status codes, and dispatcher.
module protorpc.envelope;

import protorpc.codec;
import protorpc.wire;

/// Canonical gRPC status codes (0..16).
enum StatusCode : uint
{
    ok = 0,
    cancelled = 1,
    unknown = 2,
    invalidArgument = 3,
    deadlineExceeded = 4,
    notFound = 5,
    alreadyExists = 6,
    permissionDenied = 7,
    resourceExhausted = 8,
    failedPrecondition = 9,
    aborted = 10,
    outOfRange = 11,
    unimplemented = 12,
    internal = 13,
    unavailable = 14,
    dataLoss = 15,
    unauthenticated = 16,
}

/// RPC envelope frame kind for local/framed transports.
enum FrameKind : uint
{
    unspecified = 0,
    unaryRequest = 1,
    unaryResponse = 2,
    streamOpen = 3,
    streamData = 4,
    streamClose = 5,
    cancel = 6,
    ping = 7,
    pong = 8,
}

/// Key-value metadata or trailer pair.
struct MetadataEntry
{
    @protoField(1) string key;
    @protoField(2) string value;

    mixin AssertValidProtoSchema!MetadataEntry;
}

/// Transport-agnostic RPC envelope encoded with Protobuf.
struct RpcFrame
{
    @protoField(1) FrameKind kind;
    @protoField(2) ulong correlationId;
    @protoField(3) string method;
    @protoField(4) StatusCode status;
    @protoField(5) string errorMessage;
    @protoField(6) ubyte[] payload;
    @protoField(7) MetadataEntry[] metadata;
    @protoField(8) ulong deadlineMs;

    mixin AssertValidProtoSchema!RpcFrame;
}

/// Default maximum framed envelope size (16 MiB).
enum uint maxDefaultFrameBytes = 16 * 1024 * 1024;

/// Encode a byte payload with a 4-byte little-endian length prefix.
ubyte[] encodeLengthPrefixedFrame(const(ubyte)[] payload) @safe
{
    const uint n = cast(uint) payload.length;
    auto outBuf = new ubyte[](4 + payload.length);
    outBuf[0] = cast(ubyte)(n & 0xFFu);
    outBuf[1] = cast(ubyte)((n >> 8) & 0xFFu);
    outBuf[2] = cast(ubyte)((n >> 16) & 0xFFu);
    outBuf[3] = cast(ubyte)((n >> 24) & 0xFFu);
    if (payload.length)
        outBuf[4 .. $] = payload[];
    return outBuf;
}

/// Read a 4-byte little-endian frame length header.
uint decodeFrameLength(const(ubyte)[4] hdr) @safe @nogc pure nothrow
{
    return cast(uint) hdr[0]
        | (cast(uint) hdr[1] << 8)
        | (cast(uint) hdr[2] << 16)
        | (cast(uint) hdr[3] << 24);
}

/// Decode one complete length-prefixed frame from `stream`, advancing `consumed` bytes.
/// Returns `false` if more bytes are needed or frame exceeds `maxBytes`.
bool decodeLengthPrefixedFrame(const(ubyte)[] stream, out const(ubyte)[] payload, out size_t consumed,
    uint maxBytes = maxDefaultFrameBytes) @safe @nogc pure nothrow
{
    consumed = 0;
    if (stream.length < 4)
        return false;
    const(ubyte)[4] hdr = stream[0 .. 4];
    const uint n = decodeFrameLength(hdr);
    if (n > maxBytes)
        return false;
    if (stream.length < 4 + cast(size_t) n)
        return false;
    payload = stream[4 .. 4 + cast(size_t) n];
    consumed = 4 + cast(size_t) n;
    return true;
}

/// Result returned by an RPC handler or client transport call.
struct RpcResult
{
    StatusCode status = StatusCode.ok;
    string message;
    ubyte[] payload;
    MetadataEntry[] trailers;

    bool isOk() const @safe @nogc pure nothrow
    {
        return status == StatusCode.ok;
    }

    static RpcResult ok(ubyte[] data = null, MetadataEntry[] tr = null) @safe pure nothrow
    {
        return RpcResult(StatusCode.ok, "", data, tr);
    }

    static RpcResult err(StatusCode code, string msg) @safe pure nothrow
    {
        return RpcResult(code, msg, null, null);
    }
}

/// Handler signature for a unary RPC method.
alias RpcHandler = RpcResult delegate(const ref RpcFrame req) @safe;

/// Method router shared across `mem://`, `pipe://`, `unix://`, `tcp://`, and `grpc://`.
class RpcDispatcher
{
    private RpcHandler[string] handlers;

    void register(string method, RpcHandler handler) @safe
    {
        handlers[method] = handler;
    }

    bool hasMethod(string method) const @safe
    {
        return (method in handlers) !is null;
    }

    RpcFrame dispatch(const ref RpcFrame req) @safe
    {
        RpcFrame resp;
        resp.correlationId = req.correlationId;

        if (req.kind == FrameKind.ping)
        {
            resp.kind = FrameKind.pong;
            resp.status = StatusCode.ok;
            resp.payload = req.payload.dup;
            return resp;
        }

        resp.kind = FrameKind.unaryResponse;
        resp.method = req.method;

        auto hp = req.method in handlers;
        if (hp is null || *hp is null)
        {
            resp.status = StatusCode.unimplemented;
            resp.errorMessage = "Method not implemented: " ~ req.method;
            return resp;
        }

        try
        {
            auto r = (*hp)(req);
            resp.status = r.status;
            resp.errorMessage = r.message;
            resp.payload = r.payload;
            resp.trailers_set(r.trailers);
        }
        catch (Exception ex)
        {
            resp.status = StatusCode.internal;
            resp.errorMessage = ex.msg;
        }
        return resp;
    }
}

private void trailers_set(ref RpcFrame f, MetadataEntry[] tr) @safe pure nothrow
{
    if (tr.length)
        f.metadata = tr;
}

@safe unittest
{
    RpcFrame req;
    req.kind = FrameKind.unaryRequest;
    req.correlationId = 42;
    req.method = "/test.Echo/Say";
    req.payload = (cast(const(ubyte)[]) "hello").dup;

    auto encoded = encodeMessage(req);
    auto framed = encodeLengthPrefixedFrame(encoded);
    const(ubyte)[] body;
    size_t consumed;
    assert(decodeLengthPrefixedFrame(framed, body, consumed));
    assert(consumed == framed.length);

    RpcFrame decoded;
    assert(decodeMessage(body, decoded) == WireError.none);
    assert(decoded.correlationId == 42);
    assert(decoded.method == "/test.Echo/Say");
    assert((cast(const(char)[]) decoded.payload) == "hello");
}
