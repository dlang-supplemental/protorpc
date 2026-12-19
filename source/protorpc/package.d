/// Pure-D Protobuf wire codec, CTFE schema validation, locality-aware multi-transport IPC/gRPC router,
/// and compile-time UI test probe.
module protorpc;

import std.string : strip;

/// Semantic version read directly from root `VERSION` at compile time.
enum string protorpcVersion = import("VERSION").strip;

public import protorpc.wire;
public import protorpc.codec;
public import protorpc.envelope;
public import protorpc.transport;
public import protorpc.router;
public import protorpc.probe;

version (ProtorpcNoNetwork)
{
}
else
{
    public import protorpc.grpc;
}
