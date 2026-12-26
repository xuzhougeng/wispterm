//! The clipboard through the command-line tools of the system, for programs
//! without a window: `clipboard.zig` needs the app's native bridges.
//!
//! Text goes through pipes only. What is copied here can be a secret, and
//! arguments are visible to every process of the machine.
const std = @import("std");
const builtin = @import("builtin");
const app_io = @import("../runtime.zig");

pub const Error = error{ OutOfMemory, ClipboardUnavailable };

const Command = []const []const u8;

const copy_commands: []const Command = switch (builtin.os.tag) {
    .macos => &.{&.{"/usr/bin/pbcopy"}},
    .windows => &.{&.{"clip.exe"}},
    else => &.{ &.{"wl-copy"}, &.{ "xclip", "-selection", "clipboard" }, &.{ "xsel", "--clipboard", "--input" } },
};

const paste_commands: []const Command = switch (builtin.os.tag) {
    .macos => &.{&.{"/usr/bin/pbpaste"}},
    .windows => &.{&.{ "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", "Get-Clipboard -Raw" }},
    else => &.{ &.{ "wl-paste", "--no-newline" }, &.{ "xclip", "-selection", "clipboard", "-o" }, &.{ "xsel", "--clipboard", "--output" } },
};

/// Put `text`, which must be ASCII, on the clipboard.
pub fn copy(text: []const u8) Error!void {
    for (copy_commands) |command| {
        if (feed(command, text)) return else |_| {}
    }
    return error.ClipboardUnavailable;
}

/// What is on the clipboard, `max_bytes` at most. Caller frees.
pub fn paste(allocator: std.mem.Allocator, max_bytes: usize) Error![]u8 {
    for (paste_commands) |command| {
        return capture(allocator, command, max_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
    }
    return error.ClipboardUnavailable;
}

fn feed(command: Command, text: []const u8) !void {
    const io = app_io.io();
    // Not piped: xclip and wl-copy stay behind to serve the clipboard and
    // would hold the pipe open.
    var child = try std.process.spawn(io, .{
        .argv = command,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = true,
    });
    const written = child.stdin.?.writeStreamingAll(io, text);
    child.stdin.?.close(io);
    child.stdin = null;
    const term = try child.wait(io);
    try written;
    if (term != .exited or term.exited != 0) return error.ClipboardUnavailable;
}

fn capture(allocator: std.mem.Allocator, command: Command, max_bytes: usize) ![]u8 {
    const io = app_io.io();
    var child = try std.process.spawn(io, .{
        .argv = command,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    });
    const text = app_io.readToEndAlloc(child.stdout.?, allocator, max_bytes);
    errdefer if (text) |bytes| allocator.free(bytes) else |_| {};
    child.stdout.?.close(io);
    child.stdout = null;
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) return error.ClipboardUnavailable;
    return text;
}

// ---- tests ----
// With stand-in commands: the real ones would change the user's clipboard.

test "text is fed to a command and its failure is noticed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try feed(&.{ "/bin/sh", "-c", "test \"$(cat)\" = wispctl1.abc" }, "wispctl1.abc");
    try std.testing.expectError(error.ClipboardUnavailable, feed(&.{ "/bin/sh", "-c", "cat >/dev/null; exit 3" }, "x"));
    try std.testing.expect(std.meta.isError(feed(&.{"/nonexistent/clipboard"}, "x")));
}

test "text is read from a command and its failure is noticed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const text = try capture(std.testing.allocator, &.{ "/bin/sh", "-c", "printf wispctl1.abc" }, 64);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("wispctl1.abc", text);
    try std.testing.expectError(error.ClipboardUnavailable, capture(std.testing.allocator, &.{ "/bin/sh", "-c", "printf x; exit 1" }, 64));
}
