//! The name this device goes by with other devices.
const std = @import("std");
const builtin = @import("builtin");
const app_io = @import("../runtime.zig");

pub const Buffer = [if (builtin.os.tag == .windows) 256 else std.posix.HOST_NAME_MAX]u8;

const fallback = "WispTerm";

/// `configured` (`remote-device-name`) if there is one, else the machine's
/// host name.
pub fn local(allocator: std.mem.Allocator, configured: ?[]const u8, buf: *Buffer) []const u8 {
    if (configured) |raw| {
        const name = std.mem.trim(u8, raw, " \t\r\n");
        if (name.len != 0) return name;
    }
    if (comptime builtin.os.tag == .windows) {
        const name = app_io.environ().getAlloc(allocator, "COMPUTERNAME") catch return fallback;
        defer allocator.free(name);
        if (name.len == 0 or name.len > buf.len) return fallback;
        @memcpy(buf[0..name.len], name);
        return buf[0..name.len];
    }
    return std.posix.gethostname(buf) catch fallback;
}

test "a configured name wins; a blank one is no name" {
    var buf: Buffer = undefined;
    try std.testing.expectEqualStrings("laptop", local(std.testing.allocator, " laptop ", &buf));
    const machine = local(std.testing.allocator, null, &buf);
    try std.testing.expect(machine.len != 0);
    var other: Buffer = undefined;
    try std.testing.expectEqualStrings(machine, local(std.testing.allocator, "  ", &other));
}
