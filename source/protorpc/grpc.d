/// Minimal pure-D gRPC HTTP/2 cleartext (h2c) unary framing and TCP client/server.
/// Compiled out when `version(ProtorpcNoNetwork)` is set.
module protorpc.grpc;

version (ProtorpcNoNetwork)
{
}
else
{
    import core.thread : Thread;
    import core.time : dur;
    import protorpc.envelope;
    import std.conv : to, ConvException;
    import std.socket;
    import std.string : startsWith, toLower;

    /// Standard HTTP/2 client connection preface.
    enum string http2ClientPreface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";

    /// Default maximum gRPC LPM message size (16 MiB).
    enum uint maxDefaultGrpcMessageBytes = 16 * 1024 * 1024;

    /// HTTP/2 frame type codes (RFC 9113).
    enum Http2FrameType : ubyte
    {
        data = 0x0,
        headers = 0x1,
        priority = 0x2,
        rstStream = 0x3,
        settings = 0x4,
        pushPromise = 0x5,
        ping = 0x6,
        goaway = 0x7,
        windowUpdate = 0x8,
        continuation = 0x9,
    }

    /// HTTP/2 frame flag bits.
    enum Http2Flags : ubyte
    {
        none = 0x0,
        endStream = 0x1,
        ack = 0x1,
        endHeaders = 0x4,
        padded = 0x8,
    }

    /// Decoded 9-byte HTTP/2 frame header.
    struct Http2FrameHeader
    {
        uint length;
        Http2FrameType type;
        ubyte flags;
        uint streamId;
    }

    /// Simple name-value header entry.
    struct HeaderField
    {
        string name;
        string value;
    }

    /// Encode a Protobuf payload as a 5-byte gRPC Length-Prefixed-Message.
    ubyte[] encodeGrpcMessage(const(ubyte)[] payload, bool compressed = false) @safe
    {
        const uint n = cast(uint) payload.length;
        auto buf = new ubyte[](5 + payload.length);
        buf[0] = compressed ? 1 : 0;
        buf[1] = cast(ubyte)((n >> 24) & 0xFFu);
        buf[2] = cast(ubyte)((n >> 16) & 0xFFu);
        buf[3] = cast(ubyte)((n >> 8) & 0xFFu);
        buf[4] = cast(ubyte)(n & 0xFFu);
        if (payload.length)
            buf[5 .. $] = payload[];
        return buf;
    }

    /// Decode a 5-byte gRPC Length-Prefixed-Message. Rejects invalid compression flags (>1) or oversized payloads.
    bool decodeGrpcMessage(const(ubyte)[] stream, out bool compressed, out const(ubyte)[] payload, out size_t consumed,
        uint maxBytes = maxDefaultGrpcMessageBytes) @safe @nogc pure nothrow
    {
        consumed = 0;
        compressed = false;
        if (stream.length < 5)
            return false;
        if (stream[0] > 1)
            return false;
        const uint n = (cast(uint) stream[1] << 24)
            | (cast(uint) stream[2] << 16)
            | (cast(uint) stream[3] << 8)
            | cast(uint) stream[4];
        if (n > maxBytes)
            return false;
        if (stream.length < 5 + cast(size_t) n)
            return false;
        compressed = stream[0] == 1;
        payload = stream[5 .. 5 + cast(size_t) n];
        consumed = 5 + cast(size_t) n;
        return true;
    }

    /// Encode a 9-byte HTTP/2 frame header.
    ubyte[9] encodeHttp2FrameHeader(const Http2FrameHeader h) @safe @nogc pure nothrow
    {
        ubyte[9] outHdr;
        outHdr[0] = cast(ubyte)((h.length >> 16) & 0xFFu);
        outHdr[1] = cast(ubyte)((h.length >> 8) & 0xFFu);
        outHdr[2] = cast(ubyte)(h.length & 0xFFu);
        outHdr[3] = cast(ubyte) h.type;
        outHdr[4] = h.flags;
        const uint sid = h.streamId & 0x7FFF_FFFFu;
        outHdr[5] = cast(ubyte)((sid >> 24) & 0xFFu);
        outHdr[6] = cast(ubyte)((sid >> 16) & 0xFFu);
        outHdr[7] = cast(ubyte)((sid >> 8) & 0xFFu);
        outHdr[8] = cast(ubyte)(sid & 0xFFu);
        return outHdr;
    }

    /// Decode a 9-byte HTTP/2 frame header.
    Http2FrameHeader decodeHttp2FrameHeader(const(ubyte)[9] raw) @safe @nogc pure nothrow
    {
        Http2FrameHeader h;
        h.length = (cast(uint) raw[0] << 16) | (cast(uint) raw[1] << 8) | cast(uint) raw[2];
        h.type = cast(Http2FrameType) raw[3];
        h.flags = raw[4];
        h.streamId = ((cast(uint) raw[5] << 24) | (cast(uint) raw[6] << 16) | (cast(uint) raw[7] << 8) | cast(uint) raw[8]) & 0x7FFF_FFFFu;
        return h;
    }

    /// Encode an HTTP/2 frame header followed by its payload.
    ubyte[] encodeHttp2Frame(Http2FrameType type, ubyte flags, uint streamId, const(ubyte)[] payload = null) @safe
    {
        auto hdr = encodeHttp2FrameHeader(Http2FrameHeader(cast(uint) payload.length, type, flags, streamId));
        auto buf = new ubyte[](9 + payload.length);
        buf[0 .. 9] = hdr[];
        if (payload.length)
            buf[9 .. $] = payload[];
        return buf;
    }

    // Minimal HPACK static-table + literal-without-indexing codec (RFC 7541).
    private void encodeHpackInt(ref ubyte[] buf, ubyte prefixMask, ubyte prefixBits, size_t val) @safe pure nothrow
    {
        const size_t maxPrefix = (size_t(1) << prefixBits) - 1;
        if (val < maxPrefix)
        {
            buf ~= cast(ubyte)(prefixMask | cast(ubyte) val);
            return;
        }
        buf ~= cast(ubyte)(prefixMask | cast(ubyte) maxPrefix);
        val -= maxPrefix;
        while (val >= 128)
        {
            buf ~= cast(ubyte)((val & 0x7F) | 0x80);
            val >>= 7;
        }
        buf ~= cast(ubyte) val;
    }

    private bool decodeHpackInt(const(ubyte)[] data, ref size_t pos, ubyte prefixBits, out size_t val) @safe @nogc pure nothrow
    {
        if (pos >= data.length)
            return false;
        const size_t maxPrefix = (size_t(1) << prefixBits) - 1;
        size_t result = data[pos++] & maxPrefix;
        if (result < maxPrefix)
        {
            val = result;
            return true;
        }
        uint shift = 0;
        while (pos < data.length)
        {
            const ubyte b = data[pos++];
            result += cast(size_t)(b & 0x7Fu) << shift;
            if ((b & 0x80u) == 0)
            {
                val = result;
                return true;
            }
            shift += 7;
            if (shift > 35)
                return false;
        }
        return false;
    }

    private void encodeHpackString(ref ubyte[] buf, string s) @safe pure nothrow
    {
        encodeHpackInt(buf, 0x00, 7, s.length);
        if (s.length)
            buf ~= cast(const(ubyte)[]) s;
    }

    private bool decodeHpackString(const(ubyte)[] data, ref size_t pos, out string s) @safe
    {
        if (pos >= data.length)
            return false;
        const bool huffman = (data[pos] & 0x80u) != 0;
        if (huffman)
            return false; // Peer must not force Huffman for our minimal codec.
        size_t len;
        if (!decodeHpackInt(data, pos, 7, len))
            return false;
        if (pos + len > data.length)
            return false;
        s = (cast(const(char)[]) data[pos .. pos + len]).idup;
        pos += len;
        return true;
    }

    private HeaderField staticTableEntry(size_t idx) @safe @nogc pure nothrow
    {
        switch (idx)
        {
        case 1: return HeaderField(":authority", "");
        case 2: return HeaderField(":method", "GET");
        case 3: return HeaderField(":method", "POST");
        case 4: return HeaderField(":path", "/");
        case 5: return HeaderField(":path", "/index.html");
        case 6: return HeaderField(":scheme", "http");
        case 7: return HeaderField(":scheme", "https");
        case 8: return HeaderField(":status", "200");
        case 16: return HeaderField("accept-encoding", "gzip, deflate");
        case 31: return HeaderField("content-type", "");
        case 58: return HeaderField("user-agent", "");
        default: return HeaderField("", "");
        }
    }

    /// Encode header fields using HPACK static table hits and literal-without-indexing entries.
    ubyte[] encodeHpackBlock(const(HeaderField)[] fields) @safe
    {
        ubyte[] buf;
        foreach (f; fields)
        {
            if (f.name == ":method" && f.value == "POST")
                buf ~= cast(ubyte) 0x83; // indexed 3
            else if (f.name == ":scheme" && f.value == "http")
                buf ~= cast(ubyte) 0x86; // indexed 6
            else if (f.name == ":scheme" && f.value == "https")
                buf ~= cast(ubyte) 0x87; // indexed 7
            else if (f.name == ":status" && f.value == "200")
                buf ~= cast(ubyte) 0x88; // indexed 8
            else
            {
                // Literal header field without indexing, new name.
                buf ~= cast(ubyte) 0x00;
                encodeHpackString(buf, f.name.toLower());
                encodeHpackString(buf, f.value);
            }
        }
        return buf;
    }

    /// Decode an HPACK header block produced by `encodeHpackBlock` or compatible peers (uncompressed strings).
    bool decodeHpackBlock(const(ubyte)[] data, out HeaderField[] fields) @safe
    {
        size_t pos = 0;
        while (pos < data.length)
        {
            const ubyte b = data[pos];
            if ((b & 0x80u) != 0)
            {
                size_t idx;
                if (!decodeHpackInt(data, pos, 7, idx))
                    return false;
                auto entry = staticTableEntry(idx);
                if (!entry.name.length)
                    return false;
                fields ~= entry;
            }
            else if ((b & 0xC0u) == 0x40u || (b & 0xF0u) == 0x00u || (b & 0xF0u) == 0x10u)
            {
                const ubyte prefix = (b & 0xC0u) == 0x40u ? 6 : 4;
                size_t nameIdx;
                if (!decodeHpackInt(data, pos, prefix, nameIdx))
                    return false;
                string name;
                if (nameIdx == 0)
                {
                    if (!decodeHpackString(data, pos, name))
                        return false;
                }
                else
                {
                    name = staticTableEntry(nameIdx).name;
                    if (!name.length)
                        return false;
                }
                string value;
                if (!decodeHpackString(data, pos, value))
                    return false;
                fields ~= HeaderField(name, value);
            }
            else if ((b & 0xE0u) == 0x20u)
            {
                // Dynamic table size update — skip integer.
                size_t ignored;
                if (!decodeHpackInt(data, pos, 5, ignored))
                    return false;
            }
            else
            {
                return false;
            }
        }
        return true;
    }

    private bool sendAll(Socket sock, const(ubyte)[] data) @trusted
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

    private bool recvExact(Socket sock, ubyte[] dst) @trusted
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

    private bool recvFrame(Socket sock, out Http2FrameHeader hdr, out ubyte[] payload, uint maxBytes = maxDefaultGrpcMessageBytes) @safe
    {
        ubyte[9] rawHdr;
        if (!recvExact(sock, rawHdr[]))
            return false;
        hdr = decodeHttp2FrameHeader(rawHdr);
        if (hdr.length > maxBytes)
            return false;
        payload = hdr.length ? new ubyte[](hdr.length) : null;
        if (hdr.length && !recvExact(sock, payload))
            return false;
        return true;
    }

    /// Minimal cleartext HTTP/2 (h2c) gRPC server delegating unary RPCs to `RpcDispatcher`.
    class GrpcTcpServer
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

        ushort boundPort() const @safe @nogc pure nothrow
        {
            return port_;
        }

        /// Accept and serve a single HTTP/2 gRPC connection synchronously.
        bool serveOne() @trusted
        {
            Socket client;
            try
            {
                client = listener.accept();
            }
            catch (SocketException)
            {
                return false;
            }
            scope (exit)
                client.close();
            return handleConnection(client);
        }

        void startBackground() @trusted
        {
            running = true;
            loopThread = new Thread({
                while (running)
                {
                    if (!serveOne())
                    {
                        if (!running)
                            break;
                    }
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

        private bool handleConnection(Socket client) @trusted
        {
            ubyte[http2ClientPreface.length] preface;
            if (!recvExact(client, preface[]))
                return false;
            if (cast(string) preface[] != http2ClientPreface)
                return false;

            // Send empty server SETTINGS frame.
            if (!sendAll(client, encodeHttp2Frame(Http2FrameType.settings, Http2Flags.none, 0)))
                return false;

            string reqPath;
            MetadataEntry[] reqMeta;
            ubyte[] reqData;
            uint reqStreamId = 1;
            bool gotHeaders = false;
            bool gotEnd = false;

            while (!gotEnd)
            {
                Http2FrameHeader hdr;
                ubyte[] body;
                if (!recvFrame(client, hdr, body))
                    return false;

                switch (hdr.type)
                {
                case Http2FrameType.settings:
                    if ((hdr.flags & Http2Flags.ack) == 0)
                    {
                        if (!sendAll(client, encodeHttp2Frame(Http2FrameType.settings, Http2Flags.ack, 0)))
                            return false;
                    }
                    break;
                case Http2FrameType.ping:
                    if ((hdr.flags & Http2Flags.ack) == 0)
                    {
                        if (!sendAll(client, encodeHttp2Frame(Http2FrameType.ping, Http2Flags.ack, 0, body)))
                            return false;
                    }
                    break;
                case Http2FrameType.windowUpdate:
                    break;
                case Http2FrameType.goaway:
                case Http2FrameType.rstStream:
                    return false;
                case Http2FrameType.headers:
                    reqStreamId = hdr.streamId ? hdr.streamId : 1;
                    HeaderField[] fields;
                    if (!decodeHpackBlock(body, fields))
                        return false;
                    foreach (f; fields)
                    {
                        if (f.name == ":path")
                            reqPath = f.value;
                        else if (!f.name.startsWith(":") && f.name != "content-type" && f.name != "te")
                            reqMeta ~= MetadataEntry(f.name, f.value);
                    }
                    gotHeaders = true;
                    if ((hdr.flags & Http2Flags.endStream) != 0)
                        gotEnd = true;
                    break;
                case Http2FrameType.data:
                    if (body.length)
                        reqData ~= body;
                    if ((hdr.flags & Http2Flags.endStream) != 0)
                        gotEnd = true;
                    break;
                default:
                    break;
                }
            }

            if (!gotHeaders)
                return false;

            bool compressed;
            const(ubyte)[] msgPayload;
            size_t consumed;
            RpcFrame rpcResp;
            if (!decodeGrpcMessage(reqData, compressed, msgPayload, consumed))
            {
                rpcResp.status = StatusCode.invalidArgument;
                rpcResp.errorMessage = "Malformed gRPC length-prefixed request";
            }
            else if (compressed)
            {
                rpcResp.status = StatusCode.unimplemented;
                rpcResp.errorMessage = "Compressed gRPC messages are not enabled";
            }
            else
            {
                RpcFrame rpcReq;
                rpcReq.kind = FrameKind.unaryRequest;
                rpcReq.correlationId = reqStreamId;
                rpcReq.method = reqPath;
                rpcReq.payload = msgPayload.dup;
                rpcReq.metadata = reqMeta;
                rpcResp = dispatcher.dispatch(rpcReq);
            }

            // 1. Response HEADERS (:status 200, content-type: application/grpc)
            HeaderField[] respHdrs = [
                HeaderField(":status", "200"),
                HeaderField("content-type", "application/grpc"),
            ];
            if (!sendAll(client, encodeHttp2Frame(Http2FrameType.headers, Http2Flags.endHeaders, reqStreamId, encodeHpackBlock(respHdrs))))
                return false;

            // 2. Response DATA (5-byte LPM payload)
            if (rpcResp.status == StatusCode.ok)
            {
                auto lpm = encodeGrpcMessage(rpcResp.payload, false);
                if (!sendAll(client, encodeHttp2Frame(Http2FrameType.data, Http2Flags.none, reqStreamId, lpm)))
                    return false;
            }

            // 3. Trailers HEADERS (grpc-status, optional grpc-message + custom trailers, END_STREAM | END_HEADERS)
            HeaderField[] trailers = [
                HeaderField("grpc-status", to!string(cast(uint) rpcResp.status)),
            ];
            if (rpcResp.errorMessage.length)
                trailers ~= HeaderField("grpc-message", rpcResp.errorMessage);
            foreach (m; rpcResp.metadata)
                trailers ~= HeaderField(m.key, m.value);

            const ok = sendAll(client, encodeHttp2Frame(Http2FrameType.headers,
                cast(ubyte)(Http2Flags.endStream | Http2Flags.endHeaders), reqStreamId, encodeHpackBlock(trailers)));
            // Graceful half-close + drain prevents Windows Winsock from issuing TCP RST
            // before the client reads the final trailers frame.
            try { client.shutdown(SocketShutdown.SEND); } catch (Exception) {}
            try { client.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, dur!"msecs"(50)); } catch (Exception) {}
            ubyte[256] drain;
            while (client.receive(drain[]) > 0) {}
            return ok;
        }
    }

    /// Perform a single unary gRPC HTTP/2 cleartext (h2c) call against `host:port`.
    RpcResult grpcUnaryCall(string host, ushort port, string method, const(ubyte)[] payload,
        MetadataEntry[] metadata = null) @trusted
    {
        Socket sock;
        try
        {
            auto addr = getAddress(host, port)[0];
            sock = new Socket(addr.addressFamily, SocketType.STREAM, ProtocolType.TCP);
            sock.connect(addr);
        }
        catch (Exception ex)
        {
            return RpcResult.err(StatusCode.unavailable, "gRPC connect failed: " ~ ex.msg);
        }
        scope (exit)
            sock.close();

        // Client preface + empty SETTINGS frame.
        if (!sendAll(sock, cast(const(ubyte)[]) http2ClientPreface))
            return RpcResult.err(StatusCode.unavailable, "Failed sending HTTP/2 preface");
        if (!sendAll(sock, encodeHttp2Frame(Http2FrameType.settings, Http2Flags.none, 0)))
            return RpcResult.err(StatusCode.unavailable, "Failed sending HTTP/2 SETTINGS");

        HeaderField[] reqHdrs = [
            HeaderField(":method", "POST"),
            HeaderField(":scheme", "http"),
            HeaderField(":path", method),
            HeaderField(":authority", host ~ ":" ~ to!string(port)),
            HeaderField("content-type", "application/grpc"),
            HeaderField("te", "trailers"),
        ];
        foreach (m; metadata)
            reqHdrs ~= HeaderField(m.key, m.value);

        enum uint streamId = 1;
        if (!sendAll(sock, encodeHttp2Frame(Http2FrameType.headers, Http2Flags.endHeaders, streamId, encodeHpackBlock(reqHdrs))))
            return RpcResult.err(StatusCode.unavailable, "Failed sending gRPC HEADERS");
        auto lpm = encodeGrpcMessage(payload, false);
        if (!sendAll(sock, encodeHttp2Frame(Http2FrameType.data, Http2Flags.endStream, streamId, lpm)))
            return RpcResult.err(StatusCode.unavailable, "Failed sending gRPC DATA");

        ubyte[] dataBuf;
        StatusCode status = StatusCode.unknown;
        string statusMsg;
        MetadataEntry[] trailers;
        bool sawHeaders = false;
        bool sawEnd = false;

        while (!sawEnd)
        {
            Http2FrameHeader hdr;
            ubyte[] body;
            if (!recvFrame(sock, hdr, body))
                return RpcResult.err(StatusCode.unavailable, "Connection closed before gRPC trailers");

            switch (hdr.type)
            {
            case Http2FrameType.settings:
                if ((hdr.flags & Http2Flags.ack) == 0)
                    sendAll(sock, encodeHttp2Frame(Http2FrameType.settings, Http2Flags.ack, 0));
                break;
            case Http2FrameType.ping:
                if ((hdr.flags & Http2Flags.ack) == 0)
                    sendAll(sock, encodeHttp2Frame(Http2FrameType.ping, Http2Flags.ack, 0, body));
                break;
            case Http2FrameType.data:
                if (body.length)
                    dataBuf ~= body;
                if ((hdr.flags & Http2Flags.endStream) != 0)
                    sawEnd = true;
                break;
            case Http2FrameType.headers:
                HeaderField[] fields;
                if (!decodeHpackBlock(body, fields))
                    return RpcResult.err(StatusCode.internal, "Malformed HPACK block in gRPC response");
                foreach (f; fields)
                {
                    if (f.name == "grpc-status")
                    {
                        try
                            status = cast(StatusCode) to!uint(f.value);
                        catch (ConvException)
                            status = StatusCode.unknown;
                    }
                    else if (f.name == "grpc-message")
                    {
                        statusMsg = f.value;
                    }
                    else if (sawHeaders && !f.name.startsWith(":"))
                    {
                        trailers ~= MetadataEntry(f.name, f.value);
                    }
                }
                sawHeaders = true;
                if ((hdr.flags & Http2Flags.endStream) != 0)
                    sawEnd = true;
                break;
            case Http2FrameType.rstStream:
            case Http2FrameType.goaway:
                return RpcResult.err(StatusCode.unavailable, "Server reset HTTP/2 stream");
            default:
                break;
            }
        }

        if (status != StatusCode.ok)
            return RpcResult(status, statusMsg, null, trailers);

        if (dataBuf.length == 0)
            return RpcResult.ok(null, trailers);

        bool compressed;
        const(ubyte)[] msgPayload;
        size_t consumed;
        if (!decodeGrpcMessage(dataBuf, compressed, msgPayload, consumed))
            return RpcResult.err(StatusCode.internal, "Malformed gRPC response payload");
        return RpcResult.ok(msgPayload.dup, trailers);
    }

    @safe unittest
    {
        auto raw = cast(const(ubyte)[]) "abc";
        auto lpm = encodeGrpcMessage(raw, false);
        assert(lpm.length == 8);
        bool comp;
        const(ubyte)[] body;
        size_t consumed;
        assert(decodeGrpcMessage(lpm, comp, body, consumed));
        assert(!comp && consumed == 8 && body == raw);

        // Invalid compression flag (>1) rejected.
        lpm[0] = 2;
        assert(!decodeGrpcMessage(lpm, comp, body, consumed));

        // HTTP/2 frame header round-trip.
        auto fh = Http2FrameHeader(12345, Http2FrameType.headers, Http2Flags.endHeaders, 7);
        auto enc = encodeHttp2FrameHeader(fh);
        auto dec = decodeHttp2FrameHeader(enc);
        assert(dec.length == 12345 && dec.type == Http2FrameType.headers && dec.flags == Http2Flags.endHeaders && dec.streamId == 7);

        // HPACK round-trip.
        HeaderField[] hs = [
            HeaderField(":method", "POST"),
            HeaderField(":scheme", "http"),
            HeaderField(":path", "/pkg.Svc/Call"),
            HeaderField("content-type", "application/grpc"),
            HeaderField("x-trace", "abc123"),
        ];
        auto hb = encodeHpackBlock(hs);
        HeaderField[] hsOut;
        assert(decodeHpackBlock(hb, hsOut));
        assert(hsOut.length == hs.length);
        assert(hsOut[2].value == "/pkg.Svc/Call");
        assert(hsOut[4].name == "x-trace" && hsOut[4].value == "abc123");
    }
}
