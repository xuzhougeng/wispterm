//! Loopback socket I/O for the agent-control transport — shared by the in-process
//! server (ctl/server.zig) and the standalone wisptermctl client.
//!
//! Preserve the POSIX recv/send behavior for LAN streams with socket
//! timeouts and route Windows AFD handles through Zig's network operations.
const std = @import("std");
const builtin = @import("builtin");
const socket_io = @import("../platform/socket_io.zig");

const Handle = std.Io.net.Socket.Handle;

pub const Error = error{ RecvFailed, SendFailed };

/// One receive into `buf`. Returns 0 on an orderly peer shutdown. Any failure —
/// including the SO_RCVTIMEO timeout — maps to error.RecvFailed so a read loop
/// can `catch break` (matching the previous Stream.read semantics).
pub fn recv(handle: Handle, buf: []u8) Error!usize {
    if (builtin.os.tag == .windows) return socket_io.read(handle, buf, null) catch error.RecvFailed;
    while (true) {
        const n = std.c.recv(handle, buf.ptr, buf.len, 0);
        if (n >= 0) return @intCast(n);
        if (std.posix.errno(n) != .INTR) return error.RecvFailed;
    }
}

/// Write every byte of `bytes`, looping over partial sends.
pub fn sendAll(handle: Handle, bytes: []const u8) Error!void {
    if (builtin.os.tag == .windows) return socket_io.writeAll(handle, bytes) catch error.SendFailed;
    var remaining = bytes;
    while (remaining.len > 0) {
        // Avoid SIGPIPE if a peer closed its read end.
        const n = std.c.send(handle, remaining.ptr, remaining.len, std.posix.MSG.NOSIGNAL);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        if (n <= 0) return error.SendFailed;
        remaining = remaining[@intCast(n)..];
    }
}
