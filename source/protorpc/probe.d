/// Compile-time UI test probe contract, Protobuf snapshot/command messages, and RPC service/client.
module protorpc.probe;

import protorpc.codec;
import protorpc.envelope;
import protorpc.router;
import protorpc.transport;
import protorpc.wire;

/// True when compiled with `versions "UiTestProbe"` or `versions "DewTestProbe"`.
version (UiTestProbe)
    enum bool uiTestProbeEnabled = true;
else version (DewTestProbe)
    enum bool uiTestProbeEnabled = true;
else
    enum bool uiTestProbeEnabled = false;

/// True unless compiled with `versions "DewNoRemote"` or `versions "ProtorpcNoNetwork"`.
version (DewNoRemote)
    enum bool uiRemoteControlEnabled = false;
else version (ProtorpcNoNetwork)
    enum bool uiRemoteControlEnabled = false;
else
    enum bool uiRemoteControlEnabled = true;

/// Attach to fields/constants representing stable UI anchors; validated at compile time.
struct probeAnchor
{
    string id;
}

private bool isValidAnchorChar(char c) @safe @nogc pure nothrow
{
    return (c >= 'a' && c <= 'z')
        || (c >= '0' && c <= '9')
        || c == '.' || c == '_' || c == '-';
}

/// CTFE validator ensuring every `@probeAnchor` on `T` is non-empty, lowercase `[a-z0-9._-]+`, and unique.
string validateProbeAnchors(T)()
{
    string[] seen;
    static foreach (name; __traits(allMembers, T))
    {
        static if (__traits(compiles, __traits(getAttributes, __traits(getMember, T, name))))
        {
            static foreach (attr; __traits(getAttributes, __traits(getMember, T, name)))
            {
                static if (is(typeof(attr) == probeAnchor))
                {{
                    enum id = attr.id;
                    if (id.length == 0)
                        return T.stringof ~ "." ~ name ~ ": @probeAnchor id must not be empty";
                    foreach (char c; id)
                        if (!isValidAnchorChar(c))
                            return T.stringof ~ "." ~ name ~ ": invalid @probeAnchor character in '" ~ id ~ "'";
                    foreach (prev; seen)
                        if (prev == id)
                            return T.stringof ~ "." ~ name ~ ": duplicate @probeAnchor '" ~ id ~ "'";
                    seen ~= id;
                }}
            }
        }
    }
    return "";
}

/// CTFE contract validator for `AssertTestableUi`; returns `""` when valid or when probe mode is disabled.
string validateTestableUi(AppType)()
{
    static if (uiTestProbeEnabled)
    {
        enum string anchorErr = validateProbeAnchors!AppType();
        if (anchorErr.length)
            return "Invalid @probeAnchor contract: " ~ anchorErr;
        static if (!__traits(hasMember, AppType, "probeSnapshot"))
            return AppType.stringof ~ " must define UiSnapshot probeSnapshot() when UiTestProbe/DewTestProbe is enabled";
        else static if (!is(typeof(AppType.init.probeSnapshot()) == UiSnapshot))
            return AppType.stringof ~ ".probeSnapshot() must return UiSnapshot";
        static if (!__traits(hasMember, AppType, "probeDispatch"))
            return AppType.stringof ~ " must define UiCommandResult probeDispatch(const UiCommand) when UiTestProbe/DewTestProbe is enabled";
        else static if (!is(typeof(AppType.init.probeDispatch(UiCommand.init)) == UiCommandResult))
            return AppType.stringof ~ ".probeDispatch(const UiCommand) must return UiCommandResult";
    }
    return "";
}

/// Enforce at compile time (only under `UiTestProbe`/`DewTestProbe`) that `AppType`
/// implements `probeSnapshot()` and `probeDispatch(const UiCommand)` and has valid unique `@probeAnchor` IDs.
/// Uses local imports inside CTFE lambdas so selective imports work without polluting `AppType`.
mixin template AssertTestableUi(AppType)
{
    static assert(() {
        import protorpc.probe : validateTestableUi;
        return validateTestableUi!AppType();
    }() == "", () {
        import protorpc.probe : validateTestableUi;
        return validateTestableUi!AppType();
    }());
}

// ---------------------------------------------------------------------------
// Protobuf UI Probe Messages (`protorpc.probe.v1`)
// ---------------------------------------------------------------------------

enum string probeMethodPing = "/protorpc.probe.v1.UiProbe/Ping";
enum string probeMethodGetSnapshot = "/protorpc.probe.v1.UiProbe/GetSnapshot";
enum string probeMethodDispatch = "/protorpc.probe.v1.UiProbe/Dispatch";
enum string probeMethodAuditLayout = "/protorpc.probe.v1.UiProbe/AuditLayout";

struct UiRect
{
    @protoField(1) float x = 0;
    @protoField(2) float y = 0;
    @protoField(3) float w = 0;
    @protoField(4) float h = 0;

    mixin AssertValidProtoSchema!UiRect;
}

struct UiNodeSnapshot
{
    @protoField(1) uint id;
    @protoField(2) string kind;
    @protoField(3) string anchorId;
    @protoField(4) string text;
    @protoField(5) UiRect rect;
    @protoField(6) bool visible;
    @protoField(7) bool focused;
    @protoField(8) bool checked;
    @protoField(9) UiNodeSnapshot[] children;

    mixin AssertValidProtoSchema!UiNodeSnapshot;
}

struct UiLayoutIssueMsg
{
    @protoField(1) string kind;
    @protoField(2) uint nodeId;
    @protoField(3) string nodeKind;
    @protoField(4) string text;
    @protoField(5) UiRect rect;
    @protoField(6) float overflowPx = 0;
    @protoField(7) string detail;

    mixin AssertValidProtoSchema!UiLayoutIssueMsg;
}

struct UiSnapshot
{
    @protoField(1) string appTitle;
    @protoField(2) string appVersion;
    @protoField(3) string themeMode;
    @protoField(4) float viewportW = 0;
    @protoField(5) float viewportH = 0;
    @protoField(6) float contentScale = 0;
    @protoField(7) UiNodeSnapshot root;
    @protoField(8) UiLayoutIssueMsg[] issues;
    @protoField(9) ulong frameSeq;

    mixin AssertValidProtoSchema!UiSnapshot;
}

enum UiCommandKind : uint
{
    unspecified = 0,
    clickAnchor = 1,
    clickPoint = 2,
    typeText = 3,
    pressKey = 4,
    navigate = 5,
    setTheme = 6,
    setViewport = 7,
    setInspector = 8,
    requestFrame = 9,
}

struct UiCommand
{
    @protoField(1) UiCommandKind kind;
    @protoField(2) string anchorId;
    @protoField(3) string text;
    @protoField(4) float x = 0;
    @protoField(5) float y = 0;
    @protoField(6) uint keyCode;
    @protoField(7) uint modifiers;

    mixin AssertValidProtoSchema!UiCommand;
}

struct UiCommandResult
{
    @protoField(1) bool accepted;
    @protoField(2) string message;
    @protoField(3) ulong frameSeq;

    mixin AssertValidProtoSchema!UiCommandResult;
}

struct EmptyMsg
{
    mixin AssertValidProtoSchema!EmptyMsg;
}

struct ProbePingResponse
{
    @protoField(1) string appTitle;
    @protoField(2) string appVersion;
    @protoField(3) bool testProbeEnabled;
    @protoField(4) bool remoteControlEnabled;

    mixin AssertValidProtoSchema!ProbePingResponse;
}

struct AuditLayoutResponse
{
    @protoField(1) UiLayoutIssueMsg[] issues;

    mixin AssertValidProtoSchema!AuditLayoutResponse;
}

/// Bind UI probe handlers onto any `RpcDispatcher`.
class UiProbeService
{
    private string appTitle;
    private string appVersion;
    private UiSnapshot delegate() @safe snapshotFn;
    private UiCommandResult delegate(const UiCommand cmd) @safe dispatchFn;

    this(string appTitle, string appVersion,
        UiSnapshot delegate() @safe snapshotFn,
        UiCommandResult delegate(const UiCommand cmd) @safe dispatchFn) @safe
    {
        this.appTitle = appTitle;
        this.appVersion = appVersion;
        this.snapshotFn = snapshotFn;
        this.dispatchFn = dispatchFn;
    }

    void bind(RpcDispatcher dispatcher) @safe
    {
        registerProto!(EmptyMsg, ProbePingResponse)(dispatcher, probeMethodPing,
            (const ref EmptyMsg _, out ProbePingResponse resp) @safe {
                resp.appTitle = appTitle;
                resp.appVersion = appVersion;
                resp.testProbeEnabled = uiTestProbeEnabled;
                resp.remoteControlEnabled = uiRemoteControlEnabled;
                return RpcResult.ok();
            });

        registerProto!(EmptyMsg, UiSnapshot)(dispatcher, probeMethodGetSnapshot,
            (const ref EmptyMsg _, out UiSnapshot resp) @safe {
                if (snapshotFn !is null)
                    resp = snapshotFn();
                return RpcResult.ok();
            });

        registerProto!(UiCommand, UiCommandResult)(dispatcher, probeMethodDispatch,
            (const ref UiCommand cmd, out UiCommandResult resp) @safe {
                if (dispatchFn is null)
                {
                    resp.accepted = false;
                    resp.message = "No dispatch handler bound";
                    return RpcResult.ok();
                }
                resp = dispatchFn(cmd);
                return RpcResult.ok();
            });

        registerProto!(EmptyMsg, AuditLayoutResponse)(dispatcher, probeMethodAuditLayout,
            (const ref EmptyMsg _, out AuditLayoutResponse resp) @safe {
                if (snapshotFn !is null)
                    resp.issues = snapshotFn().issues;
                return RpcResult.ok();
            });
    }
}

/// Typed client driving any `UiProbeService` over `mem://`, `pipe://`, `unix://`, `tcp://`, `grpc://`, or `auto://`.
class UiProbeClient
{
    private RpcClientTransport transport;

    this(RpcClientTransport transport) @safe pure nothrow
    {
        this.transport = transport;
    }

    RpcResult ping(out ProbePingResponse resp) @safe
    {
        EmptyMsg empty;
        return callProto!(EmptyMsg, ProbePingResponse)(transport, probeMethodPing, empty, resp);
    }

    RpcResult getSnapshot(out UiSnapshot resp) @safe
    {
        EmptyMsg empty;
        return callProto!(EmptyMsg, UiSnapshot)(transport, probeMethodGetSnapshot, empty, resp);
    }

    RpcResult dispatch(const UiCommand cmd, out UiCommandResult resp) @safe
    {
        return callProto!(UiCommand, UiCommandResult)(transport, probeMethodDispatch, cmd, resp);
    }

    RpcResult clickAnchor(string anchorId, out UiCommandResult resp) @safe
    {
        UiCommand cmd;
        cmd.kind = UiCommandKind.clickAnchor;
        cmd.anchorId = anchorId;
        return dispatch(cmd, resp);
    }

    RpcResult typeText(string anchorId, string text, out UiCommandResult resp) @safe
    {
        UiCommand cmd;
        cmd.kind = UiCommandKind.typeText;
        cmd.anchorId = anchorId;
        cmd.text = text;
        return dispatch(cmd, resp);
    }

    RpcResult auditLayout(out AuditLayoutResponse resp) @safe
    {
        EmptyMsg empty;
        return callProto!(EmptyMsg, AuditLayoutResponse)(transport, probeMethodAuditLayout, empty, resp);
    }
}
