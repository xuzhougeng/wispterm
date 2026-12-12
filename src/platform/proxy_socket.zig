//! Portable blocking socket capability for the standalone SSH proxy bridge.
const app_io = @import("../runtime.zig");
const std = @import("std");
const socket_io = @import("socket_io.zig");

pub const Socket = struct {
    stream: std.Io.net.Stream,
    read_timeout_ms: ?u32 = null,

    pub fn connect(_: std.mem.Allocator, host: []const u8, port: u16) !Socket {
        return .{ .stream = try app_io.connectTcp(host, port) };
    }

    pub fn close(self: Socket) void {
        self.stream.close(app_io.io());
    }

    /// Only the handshake copy has a timeout. The forwarded SSH session
    /// can stay idle indefinitely once the proxy has accepted the request.
    pub fn withReadTimeout(self: Socket, ms: u32) Socket {
        return .{ .stream = self.stream, .read_timeout_ms = ms };
    }

    pub fn read(self: Socket, out: []u8) !usize {
        return socket_io.read(self.stream.socket.handle, out, self.read_timeout_ms);
    }

    pub fn writeAll(self: Socket, bytes: []const u8) !void {
        try socket_io.writeAll(self.stream.socket.handle, bytes);
    }

    pub fn shutdownSend(self: Socket) void {
        self.stream.shutdown(app_io.io(), .send) catch {};
    }
};

test "proxy handshake timeout cancels the read and leaves the stream usable" {
    const io = app_io.io();
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    const client = try Socket.connect(std.testing.allocator, "127.0.0.1", server.socket.address.getPort());
    defer client.close();
    const peer = try server.accept(io);
    defer peer.close(io);

    var buf: [8]u8 = undefined;
    try std.testing.expectError(error.Timeout, client.withReadTimeout(30).read(&buf));
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll("HTTP/1.1 200 OK\r\n\r\nSSH");
    try writer.interface.flush();
    try @import("../ssh/proxy_protocol.zig").handshake(client.withReadTimeout(3000), .http, "localhost", 22);
    try std.testing.expectEqual(null, client.read_timeout_ms);
    var used: usize = 0;
    while (used < 3) {
        const n = try client.read(buf[used..3]);
        if (n == 0) return error.UnexpectedEof;
        used += n;
    }
    try std.testing.expectEqualStrings("SSH", buf[0..used]);
}
