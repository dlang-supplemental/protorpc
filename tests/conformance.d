/// Comprehensive Protobuf binary wire conformance, CTFE schema/anchor validation,
/// gRPC HTTP/2 framing, multi-transport IPC, and UiProbe end-to-end test runner.
module conformance;

version (ProtorpcUseTgc)
    import tgc.gcobj;

import core.thread : Thread;
import core.time : dur;
import protorpc;
import std.conv : to;
import std.math : isInfinity, isNaN, signbit;
import std.process : thisProcessID;
import std.stdio : writeln, writefln;

private size_t passedCount = 0;

private void check(bool cond, string label)
{
    if (!cond)
        throw new Exception("CONFORMANCE FAIL: " ~ label);
    ++passedCount;
}

// ---------------------------------------------------------------------------
// Test schemas + CTFE negative tests
// ---------------------------------------------------------------------------

struct ScalarMsg
{
    @protoField(1) int i32;
    @protoField(2) long i64;
    @protoField(3) uint u32;
    @protoField(4) ulong u64;
    @protoField(5, WireHint.sint) int s32;
    @protoField(6, WireHint.sint) long s64;
    @protoField(7, WireHint.fixed) uint f32;
    @protoField(8, WireHint.fixed) ulong f64;
    @protoField(9) bool flag;
    @protoField(10) float flt = 0;
    @protoField(11) double dbl = 0;
    @protoField(12) string str;
    @protoField(13) ubyte[] bin;
    @protoField(14) int[] packedInts;
    @protoField(15, WireHint.unpacked) int[] unpackedInts;
    @protoField(16) MetadataEntry nested;

    mixin AssertValidProtoSchema!ScalarMsg;
}

// Invalid schemas MUST fail validateProtoSchema at compile time.
struct BadDupField { @protoField(1) int a; @protoField(1) int b; }
struct BadReservedField { @protoField(19000) int a; }
struct BadZeroField { @protoField(0) int a; }
struct BadSintField { @protoField(1, WireHint.sint) uint a; }
struct BadFixedField { @protoField(1, WireHint.fixed) string a; }

static assert(validateProtoSchema!BadDupField().length > 0);
static assert(validateProtoSchema!BadReservedField().length > 0);
static assert(validateProtoSchema!BadZeroField().length > 0);
static assert(validateProtoSchema!BadSintField().length > 0);
static assert(validateProtoSchema!BadFixedField().length > 0);

// Valid & invalid UI probe anchor contracts.
struct GoodUiAnchors
{
    @probeAnchor("main.save_btn") enum saveBtn = "main.save_btn";
    @probeAnchor("settings.theme-toggle") enum themeToggle = "settings.theme-toggle";

    UiSnapshot probeSnapshot() { return UiSnapshot.init; }
    UiCommandResult probeDispatch(const UiCommand cmd) { return UiCommandResult(true, "ok", 1); }

    mixin AssertTestableUi!GoodUiAnchors;
}

struct BadDupAnchor
{
    @probeAnchor("dup.id") enum a = "dup.id";
    @probeAnchor("dup.id") enum b = "dup.id";
}
struct BadCharAnchor { @probeAnchor("Bad Space!") enum a = "Bad Space!"; }
struct BadEmptyAnchor { @probeAnchor("") enum a = ""; }

static assert(validateProbeAnchors!GoodUiAnchors() == "");
static assert(validateProbeAnchors!BadDupAnchor().length > 0);
static assert(validateProbeAnchors!BadCharAnchor().length > 0);
static assert(validateProbeAnchors!BadEmptyAnchor().length > 0);

// ---------------------------------------------------------------------------
// 1. Official Protobuf binary wire format vectors
// ---------------------------------------------------------------------------

private void testProtobufWireConformance()
{
    // Standard Google example: Test1 { int32 a = 1; } with a = 150 => 08 96 01
    {
        StackWireWriter!32 w;
        check(w.writeInt32(1, 150) == WireError.none, "varint 150 encode");
        check(w.slice() == [cast(ubyte) 0x08, 0x96, 0x01], "google vector 08 96 01");
    }
    // Standard Google example: Test2 { string b = 2; } with b = "testing" => 12 07 74 65 73 74 69 6e 67
    {
        StackWireWriter!32 w;
        check(w.writeString(2, "testing") == WireError.none, "string testing encode");
        const ubyte[] expected = [0x12, 0x07, 't', 'e', 's', 't', 'i', 'n', 'g'];
        check(w.slice() == expected, "google vector string testing");
    }
    // Canonical 10-byte negative int32 (-1)
    {
        StackWireWriter!32 w;
        check(w.writeInt32(1, -1) == WireError.none, "negative int32 encode");
        const ubyte[] expected = [0x08, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01];
        check(w.slice() == expected, "canonical 10-byte negative int32");
    }
    // ZigZag boundaries
    check(encodeZigZag32(int.min) == uint.max && decodeZigZag32(uint.max) == int.min, "zigzag32 min");
    check(encodeZigZag32(int.max) == uint.max - 1 && decodeZigZag32(uint.max - 1) == int.max, "zigzag32 max");
    check(encodeZigZag64(long.min) == ulong.max && decodeZigZag64(ulong.max) == long.min, "zigzag64 min");
    check(encodeZigZag64(long.max) == ulong.max - 1 && decodeZigZag64(ulong.max - 1) == long.max, "zigzag64 max");

    // Full struct round-trip including IEEE-754 specials, packed + unpacked repeated, nested submessage
    ScalarMsg src;
    src.i32 = -42;
    src.i64 = long.min;
    src.u32 = uint.max;
    src.u64 = ulong.max;
    src.s32 = -123456;
    src.s64 = -9876543210123L;
    src.f32 = 0xDEADBEEFu;
    src.f64 = 0x0123_4567_89AB_CDEFUL;
    src.flag = true;
    src.flt = -0.0f;
    src.dbl = double.infinity;
    src.str = "protobuf-in-d";
    src.bin = [1, 2, 3, 255];
    src.packedInts = [1, -1, 150, 0, int.max];
    src.unpackedInts = [7, 8, -9];
    src.nested = MetadataEntry("k", "v");

    const encoded = encodeMessage(src);
    ScalarMsg dst;
    check(decodeMessage(encoded, dst) == WireError.none, "full ScalarMsg decode");
    check(dst.i32 == src.i32 && dst.i64 == src.i64, "int round-trip");
    check(dst.u32 == src.u32 && dst.u64 == src.u64, "uint round-trip");
    check(dst.s32 == src.s32 && dst.s64 == src.s64, "sint round-trip");
    check(dst.f32 == src.f32 && dst.f64 == src.f64, "fixed round-trip");
    check(dst.flag == true, "bool round-trip");
    check(dst.flt == 0.0f && signbit(dst.flt) != 0, "float -0.0 preserved");
    check(isInfinity(dst.dbl) && dst.dbl > 0, "double +Inf preserved");
    check(dst.str == src.str && dst.bin == src.bin, "string/bytes round-trip");
    check(dst.packedInts == src.packedInts, "packed repeated round-trip");
    check(dst.unpackedInts == src.unpackedInts, "unpacked repeated round-trip");
    check(dst.nested.key == "k" && dst.nested.value == "v", "nested struct round-trip");

    // NaN preservation
    ScalarMsg nanMsg;
    nanMsg.dbl = double.nan;
    ScalarMsg nanOut;
    check(decodeMessage(encodeMessage(nanMsg), nanOut) == WireError.none && isNaN(nanOut.dbl), "double NaN preserved");

    // Last-value-wins + out-of-order + unknown field skipping (varint, fixed64, bytes, fixed32, nested group)
    {
        DynamicWireWriter w;
        w.writeInt32(99, 123);                   // unknown varint
        w.writeFixed64(98, 0x1122334455667788);  // unknown fixed64
        w.writeTag(97, WireType.startGroup);     // unknown nested group
        w.writeString(1, "inside-group");
        w.writeTag(97, WireType.endGroup);
        w.writeInt32(1, 10);                     // first value
        w.writeFixed32(96, 0xAABBCCDD);          // unknown fixed32
        w.writeInt32(1, 20);                     // last value wins!
        w.writeInt32(14, 101);                   // unpacked into packedInts field!
        w.writeInt32(14, 102);

        ScalarMsg dec;
        check(decodeMessage(w.bytes(), dec) == WireError.none, "unknown + group skip + last-value-wins");
        check(dec.i32 == 20, "last-value-wins scalar");
        check(dec.packedInts == [101, 102], "unpacked decoded into packed field");
    }

    // Malformed wire rejections
    ScalarMsg dummy;
    check(decodeMessage([cast(ubyte) 0x08, 0x80], dummy) == WireError.unexpectedEof, "reject truncated varint");
    check(decodeMessage([cast(ubyte) 0x08, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x02], dummy) == WireError.varintOverflow, "reject >64-bit varint");
    check(decodeMessage([cast(ubyte) 0x00], dummy) == WireError.invalidTag, "reject field 0 tag");
    check(decodeMessage([cast(ubyte) 0x0E], dummy) == WireError.invalidWireType, "reject wire type 6");
    check(decodeMessage([cast(ubyte) 0x0F], dummy) == WireError.invalidWireType, "reject wire type 7");
    check(decodeMessage([cast(ubyte) 0x62, 0x50, 0x01], dummy) == WireError.lengthOverflow, "reject length overflow");
    check(decodeMessage([cast(ubyte) 0x9C, 0x06], dummy) == WireError.unmatchedEndGroup, "reject unmatched endGroup");

    // Recursion depth limit (>100) using self-recursive UiNodeSnapshot.children (field 9).
    ubyte[] deep = null;
    foreach (_; 0 .. maxRecursionDepth + 5)
    {
        DynamicWireWriter wrap;
        wrap.writeMessage(9, deep);
        deep = wrap.take();
    }
    UiNodeSnapshot deepNode;
    check(decodeMessage(deep, deepNode) == WireError.recursionLimit, "reject recursion depth > 100");
}

// ---------------------------------------------------------------------------
// 2. Multi-transport + gRPC + UiProbe end-to-end tests
// ---------------------------------------------------------------------------

private void testProbeOverTransport(RpcClientTransport transport, string label)
{
    auto client = new UiProbeClient(transport);
    ProbePingResponse ping;
    check(client.ping(ping).isOk && ping.appTitle == "TestUI" && ping.testProbeEnabled, label ~ ": ping");

    UiSnapshot snap;
    check(client.getSnapshot(snap).isOk && snap.root.anchorId == "root.win", label ~ ": getSnapshot");
    check(snap.issues.length == 1 && snap.issues[0].nodeId == 7, label ~ ": layout issue");

    UiCommandResult res;
    auto clickStatus = client.clickAnchor("main.save_btn", res);
    check(clickStatus.isOk && res.accepted && res.message == "clicked:main.save_btn",
        label ~ ": clickAnchor (status=" ~ to!string(clickStatus.status) ~ " err=" ~ clickStatus.message ~ " accepted=" ~ to!string(res.accepted) ~ " msg=" ~ res.message ~ ")");
    check(client.typeText("main.input", "hello", res).isOk && res.accepted && res.message == "typed:main.input:hello", label ~ ": typeText");

    AuditLayoutResponse audit;
    check(client.auditLayout(audit).isOk && audit.issues.length == 1, label ~ ": auditLayout");

    // Unimplemented method returns StatusCode.unimplemented
    auto miss = transport.call("/protorpc.probe.v1.UiProbe/DoesNotExist", null);
    check(miss.status == StatusCode.unimplemented, label ~ ": unimplemented status");
}

private void testTransportsAndGrpc()
{
    auto dispatcher = new RpcDispatcher();
    auto service = new UiProbeService(
        "TestUI",
        protorpcVersion,
        () @safe {
            UiSnapshot s;
            s.appTitle = "TestUI";
            s.appVersion = protorpcVersion;
            s.themeMode = "dark";
            s.viewportW = 1280;
            s.viewportH = 720;
            s.contentScale = 1.5f;
            s.frameSeq = 99;
            s.root = UiNodeSnapshot(1, "VStack", "root.win", "", UiRect(0, 0, 1280, 720), true, false, false, [
                UiNodeSnapshot(7, "Button", "main.save_btn", "Save", UiRect(10, 10, 80, 32), true, true, false, null),
            ]);
            s.issues = [UiLayoutIssueMsg("tightHorizontalPadding", 7, "Button", "Save", UiRect(10, 10, 80, 32), 2.5f, "Tight padding")];
            return s;
        },
        (const UiCommand cmd) @safe {
            if (cmd.kind == UiCommandKind.clickAnchor)
                return UiCommandResult(true, "clicked:" ~ cmd.anchorId, 100);
            if (cmd.kind == UiCommandKind.typeText)
                return UiCommandResult(true, "typed:" ~ cmd.anchorId ~ ":" ~ cmd.text, 101);
            return UiCommandResult(false, "unsupported", 99);
        });
    service.bind(dispatcher);

    // A. mem:// transport
    const memName = "protorpc-conf-" ~ to!string(thisProcessID);
    registerMemEndpoint(memName, dispatcher);
    scope (exit) unregisterMemEndpoint(memName);
    auto memClient = connect("auto://" ~ memName);
    check(memClient.isLocal && memClient.endpoint() == "mem://" ~ memName, "auto:// picked mem://");
    testProbeOverTransport(memClient, "mem://");

    version (ProtorpcNoNetwork)
    {
    }
    else
    {
        // B. Live framed TCP transport
        auto tcpServer = new TcpRpcServer("127.0.0.1", 0, dispatcher);
        tcpServer.startBackground();
        scope (exit) tcpServer.stop();
        auto tcpClient = connect("tcp://127.0.0.1:" ~ to!string(tcpServer.boundPort));
        testProbeOverTransport(tcpClient, "tcp://");

        // C. Live gRPC HTTP/2 cleartext (h2c) transport
        auto grpcServer = new GrpcTcpServer("127.0.0.1", 0, dispatcher);
        grpcServer.startBackground();
        scope (exit) grpcServer.stop();
        auto grpcClient = connect("grpc://127.0.0.1:" ~ to!string(grpcServer.boundPort));
        testProbeOverTransport(grpcClient, "grpc://");

        // D. auto:// remote-style host:port routes to gRPC
        auto autoGrpc = connect("auto://127.0.0.1:" ~ to!string(grpcServer.boundPort));
        check(autoGrpc.endpoint() == "grpc://127.0.0.1:" ~ to!string(grpcServer.boundPort), "auto:// host:port picked grpc://");
        testProbeOverTransport(autoGrpc, "auto->grpc://");

        // E. OS local IPC (Windows Named Pipe or POSIX Unix Domain Socket)
        version (Windows)
        {
            const pipeName = "protorpc-conf-pipe-" ~ to!string(thisProcessID);
            auto pipeServer = new PipeServer(pipeName, dispatcher);
            pipeServer.startBackground();
            scope (exit) pipeServer.stop();
            Thread.sleep(dur!"msecs"(50));

            auto autoPipe = connect("auto://" ~ pipeName);
            check(autoPipe.isLocal && autoPipe.endpoint() == "pipe://" ~ pipeName, "auto:// picked live pipe://");
            testProbeOverTransport(autoPipe, "pipe://");
        }
        else version (Posix)
        {
            const sockPath = "/tmp/protorpc-conf-" ~ to!string(thisProcessID) ~ ".sock";
            auto unixServer = new UnixServer(sockPath, dispatcher);
            unixServer.startBackground();
            scope (exit) unixServer.stop();
            Thread.sleep(dur!"msecs"(50));

            auto autoUnix = connect("auto://" ~ sockPath);
            check(autoUnix.isLocal && autoUnix.endpoint() == "unix://" ~ sockPath, "auto:// picked live unix://");
            testProbeOverTransport(autoUnix, "unix://");
        }
    }
}

void testSelectiveMixinImports()
{
    static struct SelectiveMsg
    {
        import protorpc.codec : protoField, AssertValidProtoSchema;
        @protoField(1) uint value;
        mixin AssertValidProtoSchema!SelectiveMsg;
    }

    static struct SelectiveUi
    {
        import protorpc.probe : probeAnchor, AssertTestableUi, UiSnapshot, UiCommand, UiCommandResult;
        @probeAnchor("sel.btn") static immutable string btn = "sel.btn";
        UiSnapshot probeSnapshot() @safe { return UiSnapshot.init; }
        UiCommandResult probeDispatch(const UiCommand) @safe { return UiCommandResult(true, "ok", 1); }
        mixin AssertTestableUi!SelectiveUi;
    }

    SelectiveMsg m;
    m.value = 7;
    check(m.value == 7, "AssertValidProtoSchema works with selective imports");
    SelectiveUi ui;
    check(ui.probeDispatch(UiCommand.init).accepted, "AssertTestableUi works with selective imports");
}

void main()
{
    check(protorpcVersion.length > 0, "VERSION string-imported");
    check(uiTestProbeEnabled, "UiTestProbe enabled in conformance build");
    testSelectiveMixinImports();
    testProtobufWireConformance();
    testTransportsAndGrpc();
    version (ProtorpcUseTgc)
        writefln("protorpc v%s conformance (tgc): %d checks passed", protorpcVersion, passedCount);
    else
        writefln("protorpc v%s conformance: %d checks passed", protorpcVersion, passedCount);
}
