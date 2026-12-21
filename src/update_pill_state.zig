//! Whether the titlebar shows the "Update" pill: a staged update is ready to
//! restart into (Ghostty's macOS UpdatePill, magpie's header Update button).
//! Written by the updater worker, read by the titlebar renderer and by the
//! Win32/SDL hit-tests that carve the pill out of the draggable caption, so it
//! is a lone atomic with no imports.
const std = @import("std");

/// Width of the pill slot, left of the command center button, while visible.
pub const width: f32 = 84;
pub const version_max_len: usize = 32;

var ready = std.atomic.Value(bool).init(false);
var ready_version_len = std.atomic.Value(usize).init(0);
var ready_version_buf: [version_max_len]u8 = undefined;

pub fn setReady(value: bool) void {
    if (!value) ready_version_len.store(0, .release);
    ready.store(value, .release);
}

/// Publish the version before making the pill visible. The release store on
/// `ready` pairs with `readyVersion`'s acquire load, so the renderer never
/// observes a partially written tag.
pub fn setReadyWithVersion(value: bool, version: []const u8) void {
    if (!value or version.len > version_max_len) {
        setReady(false);
        return;
    }
    @memcpy(ready_version_buf[0..version.len], version);
    ready_version_len.store(version.len, .release);
    ready.store(true, .release);
}

pub fn isReady() bool {
    return ready.load(.acquire);
}

pub fn readyVersion(buf: []u8) ?[]const u8 {
    if (!ready.load(.acquire)) return null;
    const len = ready_version_len.load(.acquire);
    if (len == 0 or len > buf.len) return null;
    @memcpy(buf[0..len], ready_version_buf[0..len]);
    return buf[0..len];
}

/// Titlebar width the pill takes now (0 while hidden).
pub fn currentWidth() f32 {
    return if (isReady()) width else 0;
}

test "update pill takes width only while ready" {
    setReady(false);
    try std.testing.expectEqual(@as(f32, 0), currentWidth());
    setReady(true);
    defer setReady(false);
    try std.testing.expectEqual(width, currentWidth());
}

test "update pill publishes the staged version before becoming visible" {
    var buf: [version_max_len]u8 = undefined;
    setReadyWithVersion(true, "v1.50.0");
    defer setReady(false);
    try std.testing.expectEqualStrings("v1.50.0", readyVersion(&buf).?);
}
