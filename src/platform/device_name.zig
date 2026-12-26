//! The name this device goes by with other devices.
const std = @import("std");
const builtin = @import("builtin");
const app_io = @import("../runtime.zig");

pub const Buffer = [if (builtin.os.tag == .windows) 256 else std.posix.HOST_NAME_MAX]u8;

const fallback = "WispTerm";

/// The longest name another device accepts (`max_name_len` in ctl/peers.zig;
/// a test in ctl/setup_cli.zig checks that the two agree).
pub const max_len = 64;

/// A host name can be longer than that, domain and all. Nobody chose it, so it
/// is cut to fit: the domain goes first.
fn shorten(name: []const u8) []const u8 {
    if (name.len <= max_len) return name;
    const host = name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len];
    if (host.len == 0) return fallback;
    if (host.len <= max_len) return host;
    var end: usize = max_len;
    while (end > 0 and host[end] & 0xC0 == 0x80) end -= 1; // not inside a character
    return host[0..end];
}

/// `configured` (`remote-device-name`) if there is one, else the machine's
/// host name. A configured name is returned as it is, even one that is too long:
/// its owner should hear about that.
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
        return shorten(buf[0..name.len]);
    }
    return shorten(std.posix.gethostname(buf) catch return fallback);
}

test "a configured name wins; a blank one is no name" {
    var buf: Buffer = undefined;
    try std.testing.expectEqualStrings("laptop", local(std.testing.allocator, " laptop ", &buf));
    const machine = local(std.testing.allocator, null, &buf);
    try std.testing.expect(machine.len != 0);
    var other: Buffer = undefined;
    try std.testing.expectEqualStrings(machine, local(std.testing.allocator, "  ", &other));
}

test "a machine name that is too long is cut to what other devices accept" {
    const t = std.testing;
    const long: [max_len + 1]u8 = @splat('a');
    try t.expectEqualStrings("mac.local", shorten("mac.local"));
    try t.expectEqualStrings("build-7", shorten("build-7." ++ long));
    try t.expectEqualStrings(long[0..max_len], shorten(&long));
    try t.expectEqualStrings(long[0..max_len], shorten(long ++ ".example.com"));
    try t.expectEqualStrings(long[0 .. max_len - 1], shorten(long[0 .. max_len - 1] ++ "é"));
    try t.expectEqualStrings(fallback, shorten("." ++ long));
}
