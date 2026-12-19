# protorpc

Pure-D **Protobuf binary wire codec**, **CTFE schema validation**, **locality-aware multi-transport IPC/gRPC router**, and **compile-time UI test probe** library.

Built for headless daemons, desktop shells (`dew`/`dui`, `vibrato`), and agent/test harnesses that want typed Protobuf contracts over fast local IPC (`mem://`, Windows Named Pipes, POSIX Unix domain sockets) and network RPC (`tcp://`, HTTP/2 cleartext `grpc://`) through one shared client/server interface.

## Install

Add to `dub.sdl`:

```sdl
dependency "protorpc" version="~>0.1.0"
```

Or `dub.json`:

```json
{
  "dependencies": {
    "protorpc": "~>0.1.0"
  }
}
```

## Architecture

| Module | Purpose | Allocation / Build |
| --- | --- | --- |
| `protorpc.wire` | ZigZag, tags, `StackWireWriter`, `DynamicWireWriter`, zero-copy `WireReader`, nested group skip | `@safe @nogc pure nothrow` hot path |
| `protorpc.codec` | `@protoField`, CTFE `validateProtoSchema!T()`, `encodeMessage` / `decodeMessage` / `mergeMessage` (packed + unpacked) | `@safe`, `tgc`-friendly |
| `protorpc.envelope` | Canonical gRPC `StatusCode` (0..16), `RpcFrame`, 4-byte length-prefixed framing, `RpcDispatcher` | `@safe` |
| `protorpc.grpc` | 5-byte gRPC LPM framing, HTTP/2 frame header + minimal HPACK, `GrpcTcpServer` / `grpcUnaryCall` (h2c) | Optional (`ProtorpcNoNetwork` strips) |
| `protorpc.transport` | `mem://`, Windows Named Pipes (`pipe://`, `PIPE_REJECT_REMOTE_CLIENTS`), POSIX UDS (`unix://`), `tcp://`, `grpc://` | `mem://` always on; OS/net stripped by `ProtorpcNoNetwork` |
| `protorpc.router` | `connect("auto://...")` locality router + typed `callProto` / `registerProto` | `@safe` |
| `protorpc.probe` | `protorpc.probe.v1` UI messages, `@probeAnchor` CTFE validator, `AssertTestableUi`, `UiProbeService` / `UiProbeClient` | Active under `UiTestProbe` / `DewTestProbe` |

## Weak-hardware opt-out

Default builds include OS IPC and gRPC/TCP transports. For minimal targets or constrained hardware, select the `minimal` configuration (or set `versions "ProtorpcNoNetwork"`):

```sdl
subConfiguration "protorpc" "minimal"
```

This keeps the Protobuf codec, CTFE validator, `mem://`, and probe types while stripping sockets, named pipes, and HTTP/2 gRPC.

## Compile-time UI test probe (`UiTestProbe` / `DewTestProbe`)

```d
import protorpc.probe;

struct MyApp
{
    @probeAnchor("main.save_btn") enum saveBtn = "main.save_btn";

    UiSnapshot probeSnapshot() { /* ... */ return UiSnapshot.init; }
    UiCommandResult probeDispatch(const UiCommand cmd) { /* ... */ return UiCommandResult(true, "ok", 1); }

    mixin AssertTestableUi!MyApp;
}
```

When compiled with `versions "UiTestProbe"` (or `versions "DewTestProbe"`), D validates every `@probeAnchor` (non-empty, lowercase `[a-z0-9._-]+`, unique) and verifies `probeSnapshot` / `probeDispatch` signatures at **compile time**. In normal release builds, `uiTestProbeEnabled` is `false` and test-only hooks compile out cleanly.

## Dynamic transport routing

```d
import protorpc;

auto transport = connect("auto://devcentr-vibrato"); // chooses mem:// -> pipe:// / unix:// -> grpc://
auto probe = new UiProbeClient(transport);

ProbePingResponse ping;
assert(probe.ping(ping).isOk);
```

## Conformance & testing

```sh
dub test
dub build --build=release
dub build --config=minimal
dub run --config=conformance
dub run --root=tests/conformance-tgc
```

Conformance checks cover official Google Protobuf binary wire vectors (varints, canonical 10-byte negative `int32`, ZigZag limits, IEEE-754 `-0.0`/`NaN`/`+Inf`, packed + unpacked interop, unknown field & nested group skipping, malformed rejections, recursion depth limit 100), CTFE negative schema/anchor tests, gRPC 5-byte LPM + HTTP/2 + HPACK framing, and live round-trips over `mem://`, Windows Named Pipes / POSIX Unix sockets, `tcp://`, `grpc://`, and `auto://` — both on default GC and under `tgc`.

## License

Boost Software License 1.0 (`BSL-1.0`). See [LICENSE](LICENSE).
