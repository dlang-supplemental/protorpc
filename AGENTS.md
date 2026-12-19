# Agent notes (`dlang-supplemental/protorpc`)

- Pure-D Protobuf wire codec (`protorpc.wire`, `@safe @nogc pure nothrow`), CTFE schema validation (`protorpc.codec`), length-prefixed RPC envelope/dispatcher (`protorpc.envelope`), optional HTTP/2 gRPC (`protorpc.grpc`), multi-transport IPC (`protorpc.transport`), dynamic locality router (`protorpc.router`), and compile-time UI test probe (`protorpc.probe`).
- Version source of truth is root `VERSION` (string-imported by `protorpc.package`). Release tags match `vX.Y.Z`.
- Never add a `path="../tgc"` dependency to root `dub.sdl` (keeps DUB registry publishing clean). `tgc` conformance lives in `tests/conformance-tgc/dub.sdl`.
- Weak-hardware opt-out: `versions "ProtorpcNoNetwork"` (or DUB config `minimal`) strips sockets, pipes, and HTTP/2 gRPC while keeping the wire codec, `mem://`, and CTFE probe types available.
- Compile-time test probe mode: `versions "UiTestProbe"` (or `DewTestProbe`).
