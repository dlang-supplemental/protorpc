/// Locality-aware dynamic RPC router and typed Protobuf call helpers.
module protorpc.router;

import protorpc.codec;
import protorpc.envelope;
import protorpc.transport;
import protorpc.wire;
import std.conv : to;

/// Connect to any supported endpoint URI, automatically picking local IPC for `auto://`
/// when a local `mem://`, Windows Named Pipe, or Unix domain socket is reachable.
RpcClientTransport connect(string rawUri) @safe
{
    const uri = parseEndpointUri(rawUri);
    if (!uri.valid)
        throw new Exception("Invalid protorpc endpoint URI: " ~ rawUri);

    final switch (uri.kind)
    {
    case TransportKind.mem:
        return new MemTransport(uri.target);

    case TransportKind.namedPipe:
        version (ProtorpcNoNetwork)
            throw new Exception("pipe:// disabled by ProtorpcNoNetwork");
        else version (Windows)
            return new PipeClient(uri.target);
        else
            throw new Exception("pipe:// is only supported on Windows");

    case TransportKind.unixSocket:
        version (ProtorpcNoNetwork)
            throw new Exception("unix:// disabled by ProtorpcNoNetwork");
        else version (Posix)
            return new UnixClient(uri.target);
        else
            throw new Exception("unix:// is only supported on POSIX systems");

    case TransportKind.tcp:
        version (ProtorpcNoNetwork)
            throw new Exception("tcp:// disabled by ProtorpcNoNetwork");
        else
            return new TcpRpcClient(uri.target, uri.port);

    case TransportKind.grpc:
        version (ProtorpcNoNetwork)
            throw new Exception("grpc:// disabled by ProtorpcNoNetwork");
        else
            return new GrpcRpcClient(uri.target, uri.port);

    case TransportKind.auto_:
        // 1. In-memory endpoint registered in this process?
        if (hasMemEndpoint(uri.target))
            return new MemTransport(uri.target);

        version (ProtorpcNoNetwork)
        {
            return new MemTransport(uri.target);
        }
        else
        {
            // 2. Local OS IPC endpoint reachable?
            version (Windows)
            {
                if (isNamedPipeReachable(uri.target))
                    return new PipeClient(uri.target);
            }
            version (Posix)
            {
                if (isUnixSocketReachable(uri.target))
                    return new UnixClient(uri.target);
            }
            // 3. Remote / explicit host:port falls back to gRPC HTTP/2.
            if (uri.port != 0)
                return new GrpcRpcClient(uri.target, uri.port);

            // Default local fallback if server is not yet listening.
            version (Windows)
                return new PipeClient(uri.target);
            else version (Posix)
                return new UnixClient(uri.target);
            else
                return new MemTransport(uri.target);
        }
    }
}

/// Typed unary RPC helper encoding `req` as Protobuf and decoding the response into `resp`.
RpcResult callProto(Req, Resp)(RpcClientTransport transport, string method, const ref Req req,
    out Resp resp, MetadataEntry[] metadata = null, ulong deadlineMs = 0) @safe
{
    auto reqBytes = encodeMessage(req);
    auto res = transport.call(method, reqBytes, metadata, deadlineMs);
    if (!res.isOk)
        return res;
    if (res.payload.length)
    {
        if (auto err = decodeMessage(res.payload, resp))
            return RpcResult.err(StatusCode.internal, "Failed decoding response: " ~ to!string(err));
    }
    return res;
}

/// Register a typed unary RPC handler on `dispatcher`.
void registerProto(Req, Resp)(RpcDispatcher dispatcher, string method,
    RpcResult delegate(const ref Req req, out Resp resp) @safe handler) @safe
{
    dispatcher.register(method, (const ref RpcFrame frame) @safe {
        Req req;
        if (frame.payload.length)
        {
            if (auto err = decodeMessage(frame.payload, req))
                return RpcResult.err(StatusCode.invalidArgument, "Failed decoding request: " ~ to!string(err));
        }
        Resp resp;
        auto status = handler(req, resp);
        if (!status.isOk)
            return status;
        return RpcResult.ok(encodeMessage(resp), status.trailers);
    });
}
