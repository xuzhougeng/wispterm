//! Audit log of ctl-over-relay on the controlled device: who took control and
//! which commands changed something. One JSON object per line in
//! `<config-dir>/agent-control-remote.log`, owner-only (0600).
//! Spec: docs/protocols/device-control.md
//!
//!     {"time":"2026-12-19T08:15:30Z","device":"laptop-b","event":"session","access":"write"}
//!     {"time":"2026-12-19T08:15:31Z","device":"laptop-b","event":"send-text","surface":"term0000000000a1","bytes":12,"result":"ok"}
//!
//! What was typed is never recorded, only how much: terminal input and spawn
//! command lines carry passwords. Reads (`panes`, `get-text`, ...) are not
//! recorded either; they are frequent and change nothing.
//!
//! The log is capped: past `max_log_bytes` the file becomes
//! `agent-control-remote.log.1` (replacing the previous one) and a new file
//! starts, so it holds between one and two caps of history.
const std = @import("std");
const app_io = @import("../runtime.zig");
const protocol = @import("protocol.zig");
const platform_dirs = @import("../platform/dirs.zig");
const platform_atomic_file = @import("../platform/atomic_file.zig");

pub const basename = "agent-control-remote.log";
pub const rotated_basename = basename ++ ".1";
pub const max_log_bytes: u64 = 1024 * 1024;

pub const Result = enum {
    /// The command ran and reported success.
    ok,
    /// The command ran and reported an error (surface not found, ...).
    failed,
    /// The device's grant does not cover the command; nothing ran.
    denied,

    pub fn label(self: Result) []const u8 {
        return switch (self) {
            .ok => "ok",
            .failed => "error",
            .denied => "denied",
        };
    }
};

pub const Entry = struct {
    /// The paired device's name, as in the pairing file.
    device: []const u8,
    event: Event,

    pub const Event = union(enum) {
        /// A controller proved it holds the pairing key (its first request
        /// opened), with the access it was granted.
        session: protocol.Access,
        command: Command,
    };

    pub const Command = struct {
        cmd: protocol.Cmd,
        /// Target surface id ("" for `spawn`).
        surface: []const u8 = "",
        /// Size of the input: bytes of text or of the spawn command line.
        bytes: usize = 0,
        /// `send-keys`: how many keys.
        keys: usize = 0,
        result: Result,
    };
};

/// The entry for a write command, or null for a command that is not audited.
pub fn commandEntry(device: []const u8, req: protocol.Request, result: Result) ?Entry {
    if (protocol.cmdAccess(req.cmd) != .write) return null;
    return .{ .device = device, .event = .{ .command = .{
        .cmd = req.cmd,
        .surface = req.id,
        .bytes = req.data.len,
        .keys = req.keys.len,
        .result = result,
    } } };
}

/// One log line, newline-terminated. Caller frees.
pub fn formatLine(allocator: std.mem.Allocator, unix_seconds: i64, entry: Entry) error{OutOfMemory}![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"time\":\"");
    try appendTime(allocator, &out, unix_seconds);
    try out.appendSlice(allocator, "\",\"device\":");
    try appendJsonString(allocator, &out, entry.device);
    switch (entry.event) {
        .session => |access| try out.print(allocator, ",\"event\":\"session\",\"access\":\"{s}\"", .{access.label()}),
        .command => |c| {
            try out.print(allocator, ",\"event\":\"{s}\"", .{protocol.cmdToStr(c.cmd)});
            if (c.surface.len != 0) {
                try out.appendSlice(allocator, ",\"surface\":");
                try appendJsonString(allocator, &out, c.surface);
            }
            if (c.cmd == .send_keys) {
                try out.print(allocator, ",\"keys\":{d}", .{c.keys});
            } else {
                try out.print(allocator, ",\"bytes\":{d}", .{c.bytes});
            }
            try out.print(allocator, ",\"result\":\"{s}\"", .{c.result.label()});
        },
    }
    try out.appendSlice(allocator, "}\n");
    return out.toOwnedSlice(allocator);
}

/// ISO 8601 in UTC, to the second. A time before 1970 is written as the epoch.
fn appendTime(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), unix_seconds: i64) error{OutOfMemory}!void {
    const secs: u64 = if (unix_seconds < 0) 0 else @intCast(unix_seconds);
    const epoch_seconds: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const year_day = epoch_seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    try out.print(allocator, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        month_day.month.numeric(),
        @as(u32, month_day.day_index) + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
    });
}

fn appendJsonString(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), s: []const u8) error{OutOfMemory}!void {
    const encoded = try std.json.Stringify.valueAlloc(allocator, std.json.Value{ .string = s }, .{});
    defer allocator.free(encoded);
    try out.appendSlice(allocator, encoded);
}

// ---- the log file ----------------------------------------------------------

pub fn filePath(allocator: std.mem.Allocator) ![]const u8 {
    return platform_dirs.pathInConfigDir(allocator, basename);
}

/// Append one entry, stamped with the current time. Rotates first when the
/// file has reached `max_log_bytes`.
pub fn append(allocator: std.mem.Allocator, entry: Entry) !void {
    const path = try filePath(allocator);
    defer allocator.free(path);
    const line = try formatLine(allocator, @divFloor(app_io.milliTimestamp(), std.time.ms_per_s), entry);
    defer allocator.free(line);
    try appendLine(allocator, path, line, max_log_bytes);
}

/// `append` with the path and cap spelled out, for tests.
fn appendLine(allocator: std.mem.Allocator, path: []const u8, line: []const u8, cap: u64) !void {
    const io = app_io.io();
    const cwd = std.Io.Dir.cwd();
    // A remote session can be the first thing to write here on a fresh
    // profile, before any window has created the config directory.
    if (std.fs.path.dirname(path)) |dir| cwd.createDirPath(io, dir) catch {};

    var file = try openForAppend(path);
    var size = (try file.stat(io)).size;
    if (size >= cap) {
        file.close(io);
        const rotated = try allocator.print("{s}.1", .{path});
        defer allocator.free(rotated);
        cwd.deleteFile(io, rotated) catch {};
        try platform_atomic_file.renameAbsoluteRetryingAccessDenied(path, rotated);
        file = try openForAppend(path);
        size = 0;
    }
    defer file.close(io);
    try file.writePositionalAll(io, line, size);
}

fn openForAppend(path: []const u8) !std.Io.File {
    return std.Io.Dir.cwd().createFile(app_io.io(), path, .{
        // Windows needs read access to report the file's size.
        .read = true,
        .truncate = false,
        .permissions = app_io.permissions(0o600),
    });
}

// ---- tests ----
const t = std.testing;
const builtin = @import("builtin");

fn expectLine(expected: []const u8, unix_seconds: i64, entry: Entry) !void {
    const line = try formatLine(t.allocator, unix_seconds, entry);
    defer t.allocator.free(line);
    try t.expectEqualStrings(expected, line);
}

// 2026-12-19T08:15:30Z
const test_time: i64 = 1797668130;

test "a line names the device, the command, its target and its size, never its content" {
    const req: protocol.Request = .{ .cmd = .send_text, .id = "term0000000000a1", .data = "hunter2\n" };
    const entry = commandEntry("laptop-b", req, .ok).?;
    try expectLine(
        "{\"time\":\"2026-12-19T08:15:30Z\",\"device\":\"laptop-b\",\"event\":\"send-text\",\"surface\":\"term0000000000a1\",\"bytes\":8,\"result\":\"ok\"}\n",
        test_time,
        entry,
    );
    const line = try formatLine(t.allocator, test_time, entry);
    defer t.allocator.free(line);
    try t.expect(std.mem.indexOf(u8, line, "hunter2") == null);
}

test "send-keys records a key count; spawn records the command length and no surface" {
    try expectLine(
        "{\"time\":\"2026-12-19T08:15:30Z\",\"device\":\"laptop-b\",\"event\":\"send-keys\",\"surface\":\"s1\",\"keys\":2,\"result\":\"error\"}\n",
        test_time,
        commandEntry("laptop-b", .{ .cmd = .send_keys, .id = "s1", .keys = &.{ "ctrl+c", "enter" } }, .failed).?,
    );
    try expectLine(
        "{\"time\":\"2026-12-19T08:15:30Z\",\"device\":\"laptop-b\",\"event\":\"spawn\",\"bytes\":13,\"result\":\"denied\"}\n",
        test_time,
        commandEntry("laptop-b", .{ .cmd = .spawn, .data = "ssh prod-db-1", .cwd = "/srv" }, .denied).?,
    );
}

test "a session line records the access granted" {
    try expectLine(
        "{\"time\":\"2026-12-19T08:15:30Z\",\"device\":\"laptop-b\",\"event\":\"session\",\"access\":\"read\"}\n",
        test_time,
        .{ .device = "laptop-b", .event = .{ .session = .read } },
    );
}

test "a device name cannot break out of its field" {
    const line = try formatLine(t.allocator, test_time, .{
        .device = "evil\",\"event\":\"session\"}\n{\"x",
        .event = .{ .session = .write },
    });
    defer t.allocator.free(line);
    // Still exactly one line, and it parses back to the name as written.
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\n"));
    const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, line, .{});
    defer parsed.deinit();
    try t.expectEqualStrings("evil\",\"event\":\"session\"}\n{\"x", parsed.value.object.get("device").?.string);
    try t.expectEqualStrings("write", parsed.value.object.get("access").?.string);
}

test "only commands that change something are audited" {
    inline for (@typeInfo(protocol.Cmd).@"enum".field_names) |field_name| {
        const cmd: protocol.Cmd = @field(protocol.Cmd, field_name);
        const entry = commandEntry("d", .{ .cmd = cmd }, .ok);
        try t.expectEqual(protocol.cmdAccess(cmd) == .write, entry != null);
    }
}

test "time formatting covers the epoch, a leap day and a time before 1970" {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(t.allocator);
    try appendTime(t.allocator, &out, 0);
    try t.expectEqualStrings("1970-01-01T00:00:00Z", out.items);
    out.clearRetainingCapacity();
    try appendTime(t.allocator, &out, 1709251199); // 2024-02-29T23:59:59Z
    try t.expectEqualStrings("2024-02-29T23:59:59Z", out.items);
    out.clearRetainingCapacity();
    try appendTime(t.allocator, &out, -5);
    try t.expectEqualStrings("1970-01-01T00:00:00Z", out.items);
}

test "append adds lines to an owner-only file in the config directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(app_io.io(), ".", t.allocator);
    defer t.allocator.free(dir_path);
    platform_dirs.setTestConfigDirForCurrentThread(dir_path);
    defer platform_dirs.clearTestConfigDirForCurrentThread();

    try append(t.allocator, .{ .device = "laptop-b", .event = .{ .session = .write } });
    try append(t.allocator, commandEntry("laptop-b", .{ .cmd = .send_text, .id = "s1", .data = "ls\n" }, .ok).?);

    const content = try tmp.dir.readFileAlloc(app_io.io(), basename, t.allocator, .limited(64 * 1024));
    defer t.allocator.free(content);
    var lines = std.mem.tokenizeScalar(u8, content, '\n');
    const first = lines.next().?;
    const second = lines.next().?;
    try t.expect(lines.next() == null);
    try t.expect(std.mem.indexOf(u8, first, "\"event\":\"session\"") != null);
    try t.expect(std.mem.indexOf(u8, second, "\"event\":\"send-text\"") != null);

    if (builtin.os.tag != .windows) {
        const file = try tmp.dir.openFile(app_io.io(), basename, .{});
        defer file.close(app_io.io());
        const mode = (try file.stat(app_io.io())).permissions.toMode();
        try t.expectEqual(@as(u32, 0o600), @as(u32, @intCast(mode & 0o777)));
    }
}

test "a full log is rotated to .1 and a new one starts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(app_io.io(), ".", t.allocator);
    defer t.allocator.free(dir_path);
    const path = try std.fs.path.join(t.allocator, &.{ dir_path, basename });
    defer t.allocator.free(path);

    // A cap of 10 bytes: the first line fills the file, each later line
    // rotates what is there.
    try appendLine(t.allocator, path, "first line\n", 10);
    try appendLine(t.allocator, path, "second line\n", 10);
    try appendLine(t.allocator, path, "third line\n", 10);

    const current = try tmp.dir.readFileAlloc(app_io.io(), basename, t.allocator, .limited(1024));
    defer t.allocator.free(current);
    try t.expectEqualStrings("third line\n", current);
    const rotated = try tmp.dir.readFileAlloc(app_io.io(), rotated_basename, t.allocator, .limited(1024));
    defer t.allocator.free(rotated);
    try t.expectEqualStrings("second line\n", rotated);
}
