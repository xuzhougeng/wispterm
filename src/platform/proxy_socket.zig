//! Portable blocking socket capability for the standalone SSH proxy bridge.
//! Use recv/send rather than std.Io.net.Stream's Windows ReadFile path: Winsock
//! receive timeouts are not compatible with that file-handle read path.
const app_io = @import("../runtime.zig");
const std = @import("std");
const builtin = @import("builtin");

pub const Socket = struct {
    stream: std.Io.net.Stream,

    pub fn connect(_: std.mem.Allocator, host: []const u8, port: u16) !Socket {
        return .{ .stream = try app_io.connectTcp(host, port) };
    }

    pub fn close(self: Socket) void {
        self.stream.close(app_io.io());
    }

    pub fn read(self: Socket, out: []u8) !usize {
        if (builtin.os.tag == .windows) return @import("winsock.zig").receive(self.stream.socket.handle, out);
        var data = [_][]u8{out};
        return self.stream.read(app_io.io(), &data);
    }

    pub fn writeAll(self: Socket, bytes: []const u8) !void {
        if (builtin.os.tag == .windows) return @import("winsock.zig").sendAll(self.stream.socket.handle, bytes);
        var writer = self.stream.writer(app_io.io(), &.{});
        try writer.interface.writeAll(bytes);
    }

    pub fn shutdownSend(self: Socket) void {
        self.stream.shutdown(app_io.io(), .send) catch {};
    }

    pub fn handshakeTimeout(self: Socket, enabled: bool) !void {
        const timeout = if (builtin.os.tag == .windows)
            @as(u32, if (enabled) 10000 else 0)
        else
            std.posix.timeval{ .sec = if (enabled) 10 else 0, .usec = 0 };
        if (builtin.os.tag == .windows) {
            const ws = @import("winsock.zig");
            if (ws.setsockopt(self.stream.socket.handle, ws.SOL.SOCKET, ws.SO.RCVTIMEO, std.mem.asBytes(&timeout), @sizeOf(u32)) != 0) return error.SetTimeoutFailed;
            return;
        }
        try std.posix.setsockopt(self.stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeout));
    }
};
