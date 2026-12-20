const std = @import("std");
const builtin = @import("builtin");

pub const Backend = enum {
    windows,
    macos,
    unsupported,
};

pub fn backendForOs(os_tag: std.Target.Os.Tag) Backend {
    return switch (os_tag) {
        .windows => .windows,
        .macos => .macos,
        else => .unsupported,
    };
}

const impl = switch (backendForOs(builtin.os.tag)) {
    .windows => @import("remote_transport_windows.zig"),
    .macos => @import("remote_transport_macos.zig"),
    .unsupported => @import("remote_transport_unsupported.zig"),
};

pub const io_chunk_size = impl.io_chunk_size;
pub const WebSocketHandle = impl.WebSocketHandle;
pub const Endpoint = impl.Endpoint;
pub const BufferType = impl.BufferType;
pub const ReceiveResult = impl.ReceiveResult;
pub const Handles = impl.Handles;

pub const connect = impl.connect;
/// `connect`, also saying how the server answered when the WebSocket could
/// not be opened: `http_status.*` is the HTTP status of its answer (404, 429,
/// a page served with 200, ...), or 0 when no HTTP answer was received at all.
pub const connectReportingStatus = impl.connectReportingStatus;
pub const receive = impl.receive;
pub const sendUtf8 = impl.sendUtf8;

test "platform remote transport exposes websocket API" {
    try std.testing.expect(@hasDecl(@This(), "Endpoint"));
    try std.testing.expect(@hasDecl(@This(), "Handles"));
    try std.testing.expect(@hasDecl(@This(), "WebSocketHandle"));
    try std.testing.expect(@hasDecl(@This(), "BufferType"));
    try std.testing.expect(@hasDecl(@This(), "ReceiveResult"));

    const connect_info = @typeInfo(@TypeOf(connect)).@"fn";
    try std.testing.expectEqual(@as(usize, 2), connect_info.param_types.len);
    try std.testing.expect(connect_info.param_types[0].? == std.mem.Allocator);
    try std.testing.expect(connect_info.param_types[1].? == @This().Endpoint);

    const status_info = @typeInfo(@TypeOf(connectReportingStatus)).@"fn";
    try std.testing.expectEqual(@as(usize, 3), status_info.param_types.len);
    try std.testing.expect(status_info.param_types[1].? == @This().Endpoint);
    try std.testing.expect(status_info.param_types[2].? == *u16);

    const send_info = @typeInfo(@TypeOf(sendUtf8)).@"fn";
    try std.testing.expectEqual(@as(usize, 2), send_info.param_types.len);
    try std.testing.expect(send_info.param_types[0].? == @This().WebSocketHandle);
    try std.testing.expect(send_info.param_types[1].? == []const u8);

    const receive_info = @typeInfo(@TypeOf(receive)).@"fn";
    try std.testing.expectEqual(@as(usize, 2), receive_info.param_types.len);
    try std.testing.expect(receive_info.param_types[0].? == @This().WebSocketHandle);
    try std.testing.expect(receive_info.param_types[1].? == []u8);
}

test "platform remote transport selects backend per OS" {
    try std.testing.expectEqual(Backend.windows, backendForOs(.windows));
    try std.testing.expectEqual(Backend.unsupported, backendForOs(.linux));
    try std.testing.expectEqual(Backend.macos, backendForOs(.macos));
}
