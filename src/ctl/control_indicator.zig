//! The title bar's "controlled by <device>" text, shown while a paired device
//! has a control session open through the relay.
//!
//! Who is in control is the remote host's to know (`remote_host.Host
//! .controllers`); this module only words it, and tells a window when to
//! look again: the host's worker thread wakes the windows on every change,
//! and each window compares the host's change count with the one it last saw.
//! Spec: docs/protocols/device-control.md
const std = @import("std");
const protocol = @import("protocol.zig");
const remote_host = @import("remote_host.zig");

pub const Lang = enum { en, zh_CN };

/// Longest label: a full 64-byte name plus the words around it.
pub const max_label_len = 160;

/// The change count this window last drew. Per window thread.
threadlocal var seen: u64 = 0;

/// True once per change: the window should repaint its title bar.
pub fn changed(change_count: u64) bool {
    if (change_count == seen) return false;
    seen = change_count;
    return true;
}

/// "Controlled by laptop-b", or "" when nobody is. Says so when no device
/// has more than read access, and counts the others when there are several.
pub fn label(buf: []u8, controllers: []const remote_host.ControllerInfo, lang: Lang) []const u8 {
    if (controllers.len == 0) return "";
    const first = controllers[0].name();
    var writable = false;
    for (controllers) |controller| {
        if (controller.access == .write) writable = true;
    }
    const others = controllers.len - 1;
    return switch (lang) {
        .en => blk: {
            const tail = if (writable) "" else " (read-only)";
            if (others == 0) break :blk std.mem.print(buf, "Controlled by {s}{s}", .{ first, tail });
            break :blk std.mem.print(buf, "Controlled by {s} +{d}{s}", .{ first, others, tail });
        },
        .zh_CN => blk: {
            const tail = if (writable) "" else "（只读）";
            if (others == 0) break :blk std.mem.print(buf, "被 {s} 远程控制{s}", .{ first, tail });
            break :blk std.mem.print(buf, "被 {s} 等 {d} 台设备远程控制{s}", .{ first, controllers.len, tail });
        },
    } catch "";
}

// ---- tests ----
const t = std.testing;

fn info(name: []const u8, access: protocol.Access) remote_host.ControllerInfo {
    var out: remote_host.ControllerInfo = .{ .name_buf = undefined, .name_len = @intCast(name.len), .access = access };
    @memcpy(out.name_buf[0..name.len], name);
    return out;
}

test "nobody in control means no label at all" {
    var buf: [max_label_len]u8 = undefined;
    try t.expectEqualStrings("", label(&buf, &.{}, .en));
    try t.expectEqualStrings("", label(&buf, &.{}, .zh_CN));
}

test "one device is named; read access is said, write is the plain case" {
    var buf: [max_label_len]u8 = undefined;
    const writer = [_]remote_host.ControllerInfo{info("laptop-b", .write)};
    try t.expectEqualStrings("Controlled by laptop-b", label(&buf, &writer, .en));
    try t.expectEqualStrings("被 laptop-b 远程控制", label(&buf, &writer, .zh_CN));

    const reader = [_]remote_host.ControllerInfo{info("平板", .read)};
    try t.expectEqualStrings("Controlled by 平板 (read-only)", label(&buf, &reader, .en));
    try t.expectEqualStrings("被 平板 远程控制（只读）", label(&buf, &reader, .zh_CN));
}

test "several devices: the first is named, the rest counted, and one writer makes it writable" {
    var buf: [max_label_len]u8 = undefined;
    const mixed = [_]remote_host.ControllerInfo{ info("laptop-b", .read), info("tablet", .write), info("phone", .read) };
    try t.expectEqualStrings("Controlled by laptop-b +2", label(&buf, &mixed, .en));
    try t.expectEqualStrings("被 laptop-b 等 3 台设备远程控制", label(&buf, &mixed, .zh_CN));

    const readers = [_]remote_host.ControllerInfo{ info("laptop-b", .read), info("tablet", .read) };
    try t.expectEqualStrings("Controlled by laptop-b +1 (read-only)", label(&buf, &readers, .en));
    try t.expectEqualStrings("被 laptop-b 等 2 台设备远程控制（只读）", label(&buf, &readers, .zh_CN));
}

test "the longest names still fit the label buffer, and a buffer too small gives nothing rather than half" {
    var buf: [max_label_len]u8 = undefined;
    const long_name: [64]u8 = @splat('n');
    var full: [remote_host.max_sessions]remote_host.ControllerInfo = undefined;
    for (&full) |*slot| slot.* = info(&long_name, .read);
    try t.expect(label(&buf, &full, .zh_CN).len > 64);
    try t.expect(label(&buf, &full, .en).len > 64);

    var small: [10]u8 = undefined;
    try t.expectEqualStrings("", label(&small, &full, .en));
}

test "a window is told once per change" {
    seen = 0;
    try t.expect(!changed(0));
    try t.expect(changed(1));
    try t.expect(!changed(1));
    try t.expect(changed(3));
    try t.expect(!changed(3));
    // A host that went away reads as zero again: that is a change too.
    try t.expect(changed(0));
}
