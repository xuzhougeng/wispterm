//! Bounded reads for streams created by std.Io.net. Windows uses native AFD
//! handles, which cannot be passed to Winsock recv/send/setsockopt.
const std = @import("std");
const builtin = @import("builtin");
const app_io = @import("../runtime.zig");

const Handle = std.Io.net.Socket.Handle;

pub fn read(handle: Handle, buf: []u8, timeout_ms: ?u32) !usize {
    const io = app_io.io();
    const ms = timeout_ms orelse return readOnce(io, handle, buf);
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
    if (builtin.os.tag != .windows) {
        var vec = [_][]u8{buf};
        const result = try io.operateTimeout(.{ .net_read = .{ .socket_handle = handle, .data = &vec } }, timeout);
        return (try result.net_read).data_len;
    }

    // Zig 0.17's Windows threaded backend cannot batch .net_read with
    // a timeout. A concurrent read is cancellable. Join it on every path
    // before the caller can reuse the buffer or close the socket.
    var done: std.Io.Event = .unset;
    var task = try io.concurrent(readAndSignal, .{ io, handle, buf, &done });
    done.waitTimeout(io, timeout) catch |err| {
        // If the read won the race with cancellation, keep the bytes.
        return task.cancel(io) catch |read_err| if (read_err == error.Canceled) err else read_err;
    };
    return task.await(io);
}

fn readOnce(io: std.Io, handle: Handle, buf: []u8) !usize {
    var vec = [_][]u8{buf};
    const result = try io.operate(.{ .net_read = .{ .socket_handle = handle, .data = &vec } });
    return (try result.net_read).data_len;
}

fn readAndSignal(io: std.Io, handle: Handle, buf: []u8, done: *std.Io.Event) !usize {
    defer done.set(io);
    return readOnce(io, handle, buf);
}

pub fn writeAll(handle: Handle, bytes: []const u8) !void {
    var remaining = bytes;
    while (remaining.len > 0) {
        const result = try app_io.io().operate(.{ .net_write = .{ .socket_handle = handle, .data = &.{remaining} } });
        const n = try result.net_write;
        if (n == 0) return error.ConnectionResetByPeer;
        remaining = remaining[n..];
    }
}
