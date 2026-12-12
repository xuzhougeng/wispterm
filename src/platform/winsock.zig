//! Blocking Winsock calls for transports that need SO_RCVTIMEO on Windows.
const std = @import("std");
const Handle = std.Io.net.Socket.Handle;
pub const SOL = std.os.windows.ws2_32.SOL;
pub const SO = std.os.windows.ws2_32.SO;
pub const SOCKET_ERROR = -1;

pub extern "ws2_32" fn setsockopt(socket: Handle, level: c_int, option: c_int, value: [*]const u8, size: c_int) callconv(.winapi) c_int;
pub extern "ws2_32" fn recv(socket: Handle, buf: [*]u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
pub extern "ws2_32" fn send(socket: Handle, buf: [*]const u8, len: c_int, flags: c_int) callconv(.winapi) c_int;

pub fn receive(handle: Handle, buf: []u8) error{RecvFailed}!usize {
    const len: c_int = @intCast(@min(buf.len, std.math.maxInt(c_int)));
    const rc = recv(handle, buf.ptr, len, 0);
    if (rc == SOCKET_ERROR) return error.RecvFailed;
    return @intCast(rc);
}

pub fn sendAll(handle: Handle, bytes: []const u8) error{SendFailed}!void {
    var remaining = bytes;
    while (remaining.len > 0) {
        const len: c_int = @intCast(@min(remaining.len, std.math.maxInt(c_int)));
        const rc = send(handle, remaining.ptr, len, 0);
        if (rc <= 0) return error.SendFailed;
        remaining = remaining[@intCast(rc)..];
    }
}
