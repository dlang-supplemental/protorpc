/// Multi-transport RPC abstraction: `mem://`, Windows Named Pipes (`pipe://`),
/// POSIX Unix Domain Sockets (`unix://`), framed TCP (`tcp://`), and gRPC HTTP/2 (`grpc://`).
module protorpc.transport;

import protorpc.codec;
import protorpc.envelope;
import protorpc.wire;
import std.conv : to, ConvException;
import std.string : indexOf, lastIndexOf, startsWith;

/// Supported transport schemes.
enum TransportKind : ubyte
{
    mem,
    namedPipe,
    unixSocket,
    tcp,
    grpc,
    auto_,
}

/// Parsed endpoint URI.
struct EndpointUri
{
    TransportKind kind;
    string raw;
    string target; /// pipe name, socket path, mem name, or host
    ushort port;   /// TCP / gRPC port (0 if unset)
    bool valid;
}

/// Parse an endpoint URI (`mem://`, `pipe://`, `unix://`, `tcp://host:port`, `grpc://host:port`, `auto://...`).
EndpointUri parseEndpointUri(string raw) @safe pure
{
    EndpointUri uri;
    uri.raw = raw;
    const sep = raw.indexOf("://");
    if (sep <= 0)
        return uri;
    const scheme = raw[0 .. sep];
    const rest = raw[sep + 3 .. $];
    if (!rest.length)
        return uri;

    switch (scheme)
    {
    case "mem":
        uri.kind = TransportKind.mem;
        uri.target = rest;
        uri.valid = true;
        return uri;
    case "pipe":
        uri.kind = TransportKind.namedPipe;
        uri.target = rest;
        uri.valid = true;
        return uri;
    case "unix":
        uri.kind = TransportKind.unixSocket;
        uri.target = rest;
        uri.valid = true;
        return uri;
    case "tcp":
        uri.kind = TransportKind.tcp;
        return parseHostPort(uri, rest);
    case "grpc":
        uri.kind = TransportKind.grpc;
        return parseHostPort(uri, rest);
    case "auto":
        uri.kind = TransportKind.auto_;
        const colon = rest.lastIndexOf(':');
        if (colon > 0 && rest.indexOf('/') < 0)
        {
            if (auto p = tryParsePort(rest[colon + 1 .. $]))
            {
                uri.target = rest[0 .. colon];
                uri.port = p;
                uri.valid = true;
                return uri;
            }
        }
        uri.target = rest;
        uri.valid = true;
        return uri;
    default:
        return uri;
    }
}

private ushort tryParsePort(string s) @safe pure nothrow
{
    if (!s.length || s.length > 5)
        return 0;
    uint val = 0;
    foreach (char c; s)
    {
        if (c < '0' || c > '9')
            return 0;
        val = val * 10 + (c - '0');
        if (val > 65535)
            return 0;
    }
    return cast(ushort) val;
}

private EndpointUri parseHostPort(EndpointUri uri, string rest) @safe pure
{
    const colon = rest.lastIndexOf(':');
    if (colon <= 0)
        return uri;
    auto host = rest[0 .. colon];
    if (host.startsWith("[") && host.length > 2 && host[$ - 1] == ']')
        host = host[1 .. $ - 1];
    const p = tryParsePort(rest[colon + 1 .. $]);
    if (p == 0 || !host.length)
        return uri;
    uri.target = host;
    uri.port = p;
    uri.valid = true;
    return uri;
}

/// Shared client interface bound to whichever transport the router chooses.
interface RpcClientTransport
{
    RpcResult call(string method, const(ubyte)[] payload, MetadataEntry[] metadata = null, ulong deadlineMs = 0) @safe;
    bool isLocal() const @safe;
    string endpoint() const @safe;
    void close() @safe;
}

// ---------------------------------------------------------------------------
// In-memory transport (`mem://<name>`) — available even under ProtorpcNoNetwork
// ---------------------------------------------------------------------------

private __gshared RpcDispatcher[string] memRegistry;

/// Register a dispatcher under `mem://<name>` for zero-syscall local/test IPC.
void registerMemEndpoint(string name, RpcDispatcher dispatcher) @trusted
{
    synchronized
    {
        memRegistry[name] = dispatcher;
    }
}

/// Remove a registered `mem://<name>` endpoint.
void unregisterMemEndpoint(string name) @trusted
{
    synchronized
    {
        memRegistry.remove(name);
    }
}

/// Check whether `mem://<name>` is registered.
bool hasMemEndpoint(string name) @trusted
{
    synchronized
    {
        return (name in memRegistry) !is null;
    }
}

/// Zero-syscall in-process client transport speaking full Protobuf `RpcFrame` encoding.
class MemTransport : RpcClientTransport
{
    private string name_;
    private ulong nextId = 1;
    private bool closed;

    this(string name) @safe pure nothrow
    {
        this.name_ = name;
    }

    override RpcResult call(string method, const(ubyte)[] payload, MetadataEntry[] metadata = null, ulong deadlineMs = 0) @trusted
    {
        if (closed)
            return RpcResult.err(StatusCode.unavailable, "mem transport closed");
        RpcDispatcher disp;
        synchronized
        {
            if (auto p = name_ in memRegistry)
                disp = *p;
        }
        if (disp is null)
            return RpcResult.err(StatusCode.unavailable, "No mem endpoint registered for " ~ name_);

        RpcFrame req;
        req.kind = FrameKind.unaryRequest;
        req.correlationId = nextId++;
        req.method = method;
        req.payload = payload.dup;
        req.metadata = metadata;
        req.deadlineMs = deadlineMs;

        // Round-trip through wire encoding so mem:// tests the exact same Protobuf schema path.
        const reqBytes = encodeMessage(req);
        RpcFrame decodedReq;
        if (auto err = decodeMessage(reqBytes, decodedReq))
            return RpcResult.err(StatusCode.internal, "Request decode failed: " ~ to!string(err));

        const resp = disp.dispatch(decodedReq);
        const respBytes = encodeMessage(resp);
        RpcFrame decodedResp;
        if (auto err = decodeMessage(respBytes, decodedResp))
            return RpcResult.err(StatusCode.internal, "Response decode failed: " ~ to!string(err));

        return RpcResult(decodedResp.status, decodedResp.errorMessage, decodedResp.payload, decodedResp.metadata);
    }

    override bool isLocal() const @safe pure nothrow { return true; }
    override string endpoint() const @safe pure nothrow { return "mem://" ~ name_; }
    override void close() @safe pure nothrow { closed = true; }
}

// ---------------------------------------------------------------------------
// OS IPC + network transports (stripped under `version(ProtorpcNoNetwork)`)
// ---------------------------------------------------------------------------

version (ProtorpcNoNetwork)
{
}
else
{
    import core.thread : Thread;
    import protorpc.grpc;
    import std.socket;

    private bool sockSendAll(Socket sock, const(ubyte)[] data) @trusted
    {
        size_t sent = 0;
        while (sent < data.length)
        {
            auto n = sock.send(data[sent .. $]);
            if (n <= 0)
                return false;
            sent += cast(size_t) n;
        }
        return true;
    }

    private bool sockRecvExact(Socket sock, ubyte[] dst) @trusted
    {
        size_t got = 0;
        while (got < dst.length)
        {
            auto n = sock.receive(dst[got .. $]);
            if (n <= 0)
                return false;
            got += cast(size_t) n;
        }
        return true;
    }

    private bool handleFramedSocketExchange(Socket client, RpcDispatcher dispatcher) @trusted
    {
        ubyte[4] hdr;
        if (!sockRecvExact(client, hdr[]))
            return false;
        const uint n = decodeFrameLength(hdr);
        if (n > maxDefaultFrameBytes)
            return false;
        auto reqBytes = new ubyte[](n);
        if (n && !sockRecvExact(client, reqBytes))
            return false;

        RpcFrame req;
        RpcFrame resp;
        if (auto err = decodeMessage(reqBytes, req))
        {
            resp.kind = FrameKind.unaryResponse;
            resp.status = StatusCode.invalidArgument;
            resp.errorMessage = "Malformed RpcFrame: " ~ to!string(err);
        }
        else
        {
            resp = dispatcher.dispatch(req);
        }
        auto framed = encodeLengthPrefixedFrame(encodeMessage(resp));
        const ok = sockSendAll(client, framed);
        try { client.shutdown(SocketShutdown.SEND); } catch (Exception) {}
        return ok;
    }

    private RpcResult callFramedSocket(Socket sock, string method, const(ubyte)[] payload,
        MetadataEntry[] metadata, ulong deadlineMs, ulong corrId) @trusted
    {
        RpcFrame req;
        req.kind = FrameKind.unaryRequest;
        req.correlationId = corrId;
        req.method = method;
        req.payload = payload.dup;
        req.metadata = metadata;
        req.deadlineMs = deadlineMs;

        auto framed = encodeLengthPrefixedFrame(encodeMessage(req));
        if (!sockSendAll(sock, framed))
            return RpcResult.err(StatusCode.unavailable, "Failed writing RPC frame");

        ubyte[4] hdr;
        if (!sockRecvExact(sock, hdr[]))
            return RpcResult.err(StatusCode.unavailable, "Failed reading RPC frame header");
        const uint n = decodeFrameLength(hdr);
        if (n > maxDefaultFrameBytes)
            return RpcResult.err(StatusCode.resourceExhausted, "RPC response frame exceeds limit");
        auto respBytes = new ubyte[](n);
        if (n && !sockRecvExact(sock, respBytes))
            return RpcResult.err(StatusCode.unavailable, "Truncated RPC response frame");

        RpcFrame resp;
        if (auto err = decodeMessage(respBytes, resp))
            return RpcResult.err(StatusCode.internal, "Malformed RPC response: " ~ to!string(err));
        return RpcResult(resp.status, resp.errorMessage, resp.payload, resp.metadata);
    }

    // --- Framed TCP (`tcp://host:port`) ---

    /// Framed length-prefixed Protobuf RPC server over TCP.
    class TcpRpcServer
    {
        private Socket listener;
        private RpcDispatcher dispatcher;
        private shared bool running;
        private ushort port_;
        private Thread loopThread;

        this(string host, ushort port, RpcDispatcher dispatcher) @trusted
        {
            this.dispatcher = dispatcher;
            auto addr = parseAddress(host, port);
            listener = new Socket(addr.addressFamily, SocketType.STREAM, ProtocolType.TCP);
            listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
            listener.bind(addr);
            listener.listen(16);
            auto local = listener.localAddress;
            if (auto ia = cast(InternetAddress) local)
                port_ = ia.port;
            else if (auto ia6 = cast(Internet6Address) local)
                port_ = ia6.port;
        }

        ushort boundPort() const @safe @nogc pure nothrow { return port_; }

        bool serveOne() @trusted
        {
            Socket client;
            try { client = listener.accept(); }
            catch (SocketException) { return false; }
            scope (exit) client.close();
            return handleFramedSocketExchange(client, dispatcher);
        }

        void startBackground() @trusted
        {
            running = true;
            loopThread = new Thread({
                while (running)
                {
                    if (!serveOne() && !running)
                        break;
                }
            });
            loopThread.isDaemon = true;
            loopThread.start();
        }

        void stop() @trusted
        {
            running = false;
            if (listener !is null)
            {
                try { listener.shutdown(SocketShutdown.BOTH); } catch (Exception) {}
                try { listener.close(); } catch (Exception) {}
            }
            if (loopThread !is null)
            {
                try { loopThread.join(false); } catch (Exception) {}
                loopThread = null;
            }
        }
    }

    /// Framed TCP client transport (`tcp://host:port`).
    class TcpRpcClient : RpcClientTransport
    {
        private string host_;
        private ushort port_;
        private ulong nextId = 1;
        private bool closed;

        this(string host, ushort port) @safe pure nothrow
        {
            this.host_ = host;
            this.port_ = port;
        }

        override RpcResult call(string method, const(ubyte)[] payload, MetadataEntry[] metadata = null, ulong deadlineMs = 0) @trusted
        {
            if (closed)
                return RpcResult.err(StatusCode.unavailable, "tcp transport closed");
            Socket sock;
            try
            {
                auto addr = getAddress(host_, port_)[0];
                sock = new Socket(addr.addressFamily, SocketType.STREAM, ProtocolType.TCP);
                sock.connect(addr);
            }
            catch (Exception ex)
            {
                return RpcResult.err(StatusCode.unavailable, "TCP connect failed: " ~ ex.msg);
            }
            scope (exit) sock.close();
            return callFramedSocket(sock, method, payload, metadata, deadlineMs, nextId++);
        }

        override bool isLocal() const @safe pure nothrow
        {
            return host_ == "127.0.0.1" || host_ == "localhost" || host_ == "::1";
        }
        override string endpoint() const @safe pure { return "tcp://" ~ host_ ~ ":" ~ to!string(port_); }
        override void close() @safe pure nothrow { closed = true; }
    }

    // --- gRPC HTTP/2 (`grpc://host:port`) ---

    /// gRPC HTTP/2 cleartext client transport (`grpc://host:port`).
    class GrpcRpcClient : RpcClientTransport
    {
        private string host_;
        private ushort port_;
        private bool closed;

        this(string host, ushort port) @safe pure nothrow
        {
            this.host_ = host;
            this.port_ = port;
        }

        override RpcResult call(string method, const(ubyte)[] payload, MetadataEntry[] metadata = null, ulong deadlineMs = 0) @trusted
        {
            if (closed)
                return RpcResult.err(StatusCode.unavailable, "grpc transport closed");
            return grpcUnaryCall(host_, port_, method, payload, metadata);
        }

        override bool isLocal() const @safe pure nothrow
        {
            return host_ == "127.0.0.1" || host_ == "localhost" || host_ == "::1";
        }
        override string endpoint() const @safe pure { return "grpc://" ~ host_ ~ ":" ~ to!string(port_); }
        override void close() @safe pure nothrow { closed = true; }
    }

    // --- Windows Named Pipe (`pipe://<name>`) ---

    version (Windows)
    {
        import core.sys.windows.windows;
        import std.utf : toUTF16z;

        private enum uint PIPE_REJECT_REMOTE_CLIENTS_FLAG = 0x0000_0008u;

        private string windowsPipePath(string name) @safe pure
        {
            if (name.startsWith(`\\.\pipe\`))
                return name;
            return `\\.\pipe\` ~ name;
        }

        private bool pipeWriteAll(HANDLE h, const(ubyte)[] data) @trusted
        {
            size_t sent = 0;
            while (sent < data.length)
            {
                DWORD written = 0;
                const DWORD chunk = cast(DWORD)(data.length - sent);
                if (!WriteFile(h, data.ptr + sent, chunk, &written, null) || written == 0)
                    return false;
                sent += cast(size_t) written;
            }
            FlushFileBuffers(h);
            return true;
        }

        private bool pipeReadExact(HANDLE h, ubyte[] dst) @trusted
        {
            size_t got = 0;
            while (got < dst.length)
            {
                DWORD read = 0;
                const DWORD chunk = cast(DWORD)(dst.length - got);
                if (!ReadFile(h, dst.ptr + got, chunk, &read, null) || read == 0)
                    return false;
                got += cast(size_t) read;
            }
            return true;
        }

        /// Check whether a local Windows Named Pipe exists right now.
        bool isNamedPipeReachable(string name) @trusted
        {
            auto path = windowsPipePath(name).toUTF16z;
            return WaitNamedPipeW(path, 50) != 0;
        }

        /// Windows Named Pipe RPC server (`\\.\pipe\<name>`) rejecting remote clients.
        class PipeServer
        {
            private string pipeName;
            private string fullPath;
            private RpcDispatcher dispatcher;
            private shared bool running;
            private Thread loopThread;

            this(string name, RpcDispatcher dispatcher) @safe pure
            {
                this.pipeName = name;
                this.fullPath = windowsPipePath(name);
                this.dispatcher = dispatcher;
            }

            private HANDLE createInstance() @trusted
            {
                return CreateNamedPipeW(
                    fullPath.toUTF16z,
                    PIPE_ACCESS_DUPLEX,
                    PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS_FLAG,
                    PIPE_UNLIMITED_INSTANCES,
                    65536,
                    65536,
                    0,
                    null);
            }

            private void serveClientHandle(HANDLE h) @trusted
            {
                scope (exit)
                {
                    DisconnectNamedPipe(h);
                    CloseHandle(h);
                }

                ubyte[4] hdr;
                if (!pipeReadExact(h, hdr[]))
                    return;
                const uint n = decodeFrameLength(hdr);
                if (n > maxDefaultFrameBytes)
                    return;
                auto reqBytes = new ubyte[](n);
                if (n && !pipeReadExact(h, reqBytes))
                    return;

                RpcFrame req;
                RpcFrame resp;
                if (auto err = decodeMessage(reqBytes, req))
                {
                    resp.kind = FrameKind.unaryResponse;
                    resp.status = StatusCode.invalidArgument;
                    resp.errorMessage = "Malformed RpcFrame: " ~ to!string(err);
                }
                else
                {
                    resp = dispatcher.dispatch(req);
                }
                pipeWriteAll(h, encodeLengthPrefixedFrame(encodeMessage(resp)));
            }

            bool serveOne() @trusted
            {
                auto h = createInstance();
                if (h == INVALID_HANDLE_VALUE)
                    return false;
                const BOOL connected = ConnectNamedPipe(h, null) ? TRUE : (GetLastError() == ERROR_PIPE_CONNECTED ? TRUE : FALSE);
                if (!connected || !running)
                {
                    CloseHandle(h);
                    return false;
                }
                serveClientHandle(h);
                return true;
            }

            void startBackground() @trusted
            {
                running = true;
                loopThread = new Thread({
                    // Keep the next listening instance created before serving the previous client
                    // so back-to-back client calls never see a brief ERROR_FILE_NOT_FOUND gap.
                    auto h = createInstance();
                    while (running && h != INVALID_HANDLE_VALUE)
                    {
                        const BOOL connected = ConnectNamedPipe(h, null) ? TRUE : (GetLastError() == ERROR_PIPE_CONNECTED ? TRUE : FALSE);
                        if (!connected || !running)
                        {
                            CloseHandle(h);
                            break;
                        }
                        auto next = createInstance();
                        serveClientHandle(h);
                        h = next;
                    }
                    if (h != INVALID_HANDLE_VALUE && !running)
                        CloseHandle(h);
                });
                loopThread.isDaemon = true;
                loopThread.start();
            }

            void stop() @trusted
            {
                running = false;
                // Wake any pending ConnectNamedPipe call with a harmless open/close.
                auto wake = CreateFileW(fullPath.toUTF16z, GENERIC_READ | GENERIC_WRITE, 0, null, OPEN_EXISTING, 0, null);
                if (wake != INVALID_HANDLE_VALUE)
                    CloseHandle(wake);
                if (loopThread !is null)
                {
                    try { loopThread.join(false); } catch (Exception) {}
                    loopThread = null;
                }
            }
        }

        /// Windows Named Pipe client transport (`pipe://<name>`).
        class PipeClient : RpcClientTransport
        {
            private string name_;
            private string fullPath;
            private ulong nextId = 1;
            private bool closed;

            this(string name) @safe pure
            {
                this.name_ = name;
                this.fullPath = windowsPipePath(name);
            }

            override RpcResult call(string method, const(ubyte)[] payload, MetadataEntry[] metadata = null, ulong deadlineMs = 0) @trusted
            {
                if (closed)
                    return RpcResult.err(StatusCode.unavailable, "pipe transport closed");

                auto pathW = fullPath.toUTF16z;
                HANDLE h = INVALID_HANDLE_VALUE;
                foreach (attempt; 0 .. 10)
                {
                    h = CreateFileW(pathW, GENERIC_READ | GENERIC_WRITE, 0, null, OPEN_EXISTING, 0, null);
                    if (h != INVALID_HANDLE_VALUE)
                        break;
                    const err = GetLastError();
                    if (err == ERROR_PIPE_BUSY || err == ERROR_FILE_NOT_FOUND)
                    {
                        WaitNamedPipeW(pathW, 100);
                        continue;
                    }
                    break;
                }
                if (h == INVALID_HANDLE_VALUE)
                    return RpcResult.err(StatusCode.unavailable, "Failed opening named pipe: " ~ fullPath);
                scope (exit) CloseHandle(h);

                RpcFrame req;
                req.kind = FrameKind.unaryRequest;
                req.correlationId = nextId++;
                req.method = method;
                req.payload = payload.dup;
                req.metadata = metadata;
                req.deadlineMs = deadlineMs;

                if (!pipeWriteAll(h, encodeLengthPrefixedFrame(encodeMessage(req))))
                    return RpcResult.err(StatusCode.unavailable, "Failed writing to named pipe");

                ubyte[4] hdr;
                if (!pipeReadExact(h, hdr[]))
                    return RpcResult.err(StatusCode.unavailable, "Failed reading named pipe response header");
                const uint n = decodeFrameLength(hdr);
                if (n > maxDefaultFrameBytes)
                    return RpcResult.err(StatusCode.resourceExhausted, "Named pipe response exceeds limit");
                auto respBytes = new ubyte[](n);
                if (n && !pipeReadExact(h, respBytes))
                    return RpcResult.err(StatusCode.unavailable, "Truncated named pipe response");

                RpcFrame resp;
                if (auto err = decodeMessage(respBytes, resp))
                    return RpcResult.err(StatusCode.internal, "Malformed pipe RPC response: " ~ to!string(err));
                return RpcResult(resp.status, resp.errorMessage, resp.payload, resp.metadata);
            }

            override bool isLocal() const @safe pure nothrow { return true; }
            override string endpoint() const @safe pure nothrow { return "pipe://" ~ name_; }
            override void close() @safe pure nothrow { closed = true; }
        }
    }

    // --- POSIX Unix Domain Socket (`unix://<path>`) ---

    version (Posix)
    {
        import std.file : exists, remove;

        bool isUnixSocketReachable(string path) @trusted
        {
            return exists(path);
        }

        class UnixServer
        {
            private string path;
            private Socket listener;
            private RpcDispatcher dispatcher;
            private shared bool running;
            private Thread loopThread;

            this(string path, RpcDispatcher dispatcher) @trusted
            {
                this.path = path;
                this.dispatcher = dispatcher;
                if (exists(path))
                    remove(path);
                listener = new Socket(AddressFamily.UNIX, SocketType.STREAM);
                listener.bind(new UnixAddress(path));
                listener.listen(16);
            }

            bool serveOne() @trusted
            {
                Socket client;
                try { client = listener.accept(); }
                catch (SocketException) { return false; }
                scope (exit) client.close();
                return handleFramedSocketExchange(client, dispatcher);
            }

            void startBackground() @trusted
            {
                running = true;
                loopThread = new Thread({
                    while (running)
                    {
                        if (!serveOne() && !running)
                            break;
                    }
                });
                loopThread.isDaemon = true;
                loopThread.start();
            }

            void stop() @trusted
            {
                running = false;
                if (listener !is null)
                {
                    try { listener.shutdown(SocketShutdown.BOTH); } catch (Exception) {}
                    try { listener.close(); } catch (Exception) {}
                }
                if (exists(path))
                {
                    try { remove(path); } catch (Exception) {}
                }
                if (loopThread !is null)
                {
                    try { loopThread.join(false); } catch (Exception) {}
                    loopThread = null;
                }
            }
        }

        class UnixClient : RpcClientTransport
        {
            private string path_;
            private ulong nextId = 1;
            private bool closed;

            this(string path) @safe pure nothrow
            {
                this.path_ = path;
            }

            override RpcResult call(string method, const(ubyte)[] payload, MetadataEntry[] metadata = null, ulong deadlineMs = 0) @trusted
            {
                if (closed)
                    return RpcResult.err(StatusCode.unavailable, "unix transport closed");
                Socket sock;
                try
                {
                    sock = new Socket(AddressFamily.UNIX, SocketType.STREAM);
                    sock.connect(new UnixAddress(path_));
                }
                catch (Exception ex)
                {
                    return RpcResult.err(StatusCode.unavailable, "Unix socket connect failed: " ~ ex.msg);
                }
                scope (exit) sock.close();
                return callFramedSocket(sock, method, payload, metadata, deadlineMs, nextId++);
            }

            override bool isLocal() const @safe pure nothrow { return true; }
            override string endpoint() const @safe pure nothrow { return "unix://" ~ path_; }
            override void close() @safe pure nothrow { closed = true; }
        }
    }
}

@safe unittest
{
    auto p = parseEndpointUri("pipe://devcentr-vibrato");
    assert(p.valid && p.kind == TransportKind.namedPipe && p.target == "devcentr-vibrato");

    auto g = parseEndpointUri("grpc://127.0.0.1:50051");
    assert(g.valid && g.kind == TransportKind.grpc && g.target == "127.0.0.1" && g.port == 50051);

    auto a = parseEndpointUri("auto://my-daemon");
    assert(a.valid && a.kind == TransportKind.auto_ && a.target == "my-daemon" && a.port == 0);

    auto ah = parseEndpointUri("auto://127.0.0.1:9000");
    assert(ah.valid && ah.kind == TransportKind.auto_ && ah.target == "127.0.0.1" && ah.port == 9000);

    assert(!parseEndpointUri("bogus://x").valid);
    assert(!parseEndpointUri("tcp://onlyhost").valid);
}
