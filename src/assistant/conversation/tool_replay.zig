//! Bounded copies of finished tool calls, so later turns can show the model
//! what it actually did.
//!
//! A turn's live transcript holds every tool call, but it is dropped when the
//! turn ends. Sending only the final texts of earlier turns teaches the model
//! to answer with text alone: it sees itself write "scheduled a check in 2
//! minutes" with no `continue_later` next to it, and copies that. The calls of
//! earlier turns are therefore replayed, with clipped results and only the
//! most recent ones, to keep the request size bounded.
const std = @import("std");

/// Result text kept per call. The tail gets most of it: terminal output ends
/// with what matters.
pub const MAX_RESULT_BYTES: usize = 1200;
const RESULT_HEAD_BYTES: usize = 300;
/// Calls with larger arguments (whole files) are not replayed. Arguments are
/// JSON, so they cannot be clipped.
pub const MAX_ARGUMENTS_BYTES: usize = 4096;
/// At most this many calls are replayed. Older ones are dropped STEP at a
/// time, so the request prefix stays the same between most turns and provider
/// prompt caches keep working.
pub const MAX_CALLS: usize = 40;
const STEP: usize = 20;

const OMITTED = "\n[... output shortened ...]\n";

pub const ToolReplay = struct {
    name: []u8,
    arguments: []u8,
    result: []u8,

    /// Copies a finished call. Returns null for a call that cannot be replayed
    /// faithfully: no name, oversized arguments, or arguments that are not a
    /// JSON object (the Anthropic request embeds them verbatim).
    pub fn init(allocator: std.mem.Allocator, name: []const u8, arguments: []const u8, result: []const u8) !?ToolReplay {
        if (name.len == 0) return null;
        const args = std.mem.trim(u8, arguments, " \t\r\n");
        const args_text = if (args.len == 0) "{}" else args;
        if (args_text.len > MAX_ARGUMENTS_BYTES or !try isJsonObject(allocator, args_text)) return null;

        const name_copy = try allocator.dupe(u8, name);
        errdefer allocator.free(name_copy);
        const args_copy = try allocator.dupe(u8, args_text);
        errdefer allocator.free(args_copy);
        return .{ .name = name_copy, .arguments = args_copy, .result = try clipResult(allocator, result) };
    }

    pub fn deinit(self: ToolReplay, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.arguments);
        allocator.free(self.result);
    }
};

/// How many of the oldest `total` calls to leave out.
pub fn skippedCalls(total: usize) usize {
    if (total <= MAX_CALLS) return 0;
    const over = total - MAX_CALLS;
    return (over + STEP - 1) / STEP * STEP;
}

fn isJsonObject(allocator: std.mem.Allocator, text: []const u8) !bool {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer parsed.deinit();
    return parsed.value == .object;
}

fn clipResult(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    if (text.len <= MAX_RESULT_BYTES) return allocator.dupe(u8, text);
    var head = RESULT_HEAD_BYTES;
    while (head > 0 and isContinuation(text[head])) head -= 1;
    var tail = text.len - (MAX_RESULT_BYTES - RESULT_HEAD_BYTES);
    while (tail < text.len and isContinuation(text[tail])) tail += 1;
    return std.mem.concat(allocator, u8, &.{ text[0..head], OMITTED, text[tail..] });
}

fn isContinuation(byte: u8) bool {
    return byte & 0xC0 == 0x80;
}

test "tool replay copies a call and treats empty arguments as an empty object" {
    const a = std.testing.allocator;
    const replay = (try ToolReplay.init(a, "terminal_snapshot", " ", "$ ")).?;
    defer replay.deinit(a);
    try std.testing.expectEqualStrings("terminal_snapshot", replay.name);
    try std.testing.expectEqualStrings("{}", replay.arguments);
    try std.testing.expectEqualStrings("$ ", replay.result);
}

test "tool replay refuses arguments it cannot send back unchanged" {
    const a = std.testing.allocator;
    try std.testing.expect(try ToolReplay.init(a, "exec", "{\"command\":", "") == null);
    try std.testing.expect(try ToolReplay.init(a, "exec", "[1]", "") == null);
    try std.testing.expect(try ToolReplay.init(a, "", "{}", "") == null);
    const filler: [MAX_ARGUMENTS_BYTES]u8 = @splat('x');
    const big = try std.mem.concat(a, u8, &.{ "{\"content\":\"", &filler, "\"}" });
    defer a.free(big);
    try std.testing.expect(try ToolReplay.init(a, "write_file", big, "") == null);
}

test "tool replay clips long results to the start and the end on UTF-8 boundaries" {
    const a = std.testing.allocator;
    const middle: [2000][3]u8 = @splat("装".*);
    const text = try std.mem.concat(a, u8, &.{ "BEGIN", std.mem.sliceAsBytes(&middle), "END" });
    defer a.free(text);
    const replay = (try ToolReplay.init(a, "exec", "{}", text)).?;
    defer replay.deinit(a);
    try std.testing.expect(replay.result.len <= MAX_RESULT_BYTES + OMITTED.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(replay.result));
    try std.testing.expect(std.mem.startsWith(u8, replay.result, "BEGIN"));
    try std.testing.expect(std.mem.endsWith(u8, replay.result, "END"));
    try std.testing.expect(std.mem.indexOf(u8, replay.result, "output shortened") != null);
}

test "tool replay drops the oldest calls in steps" {
    try std.testing.expectEqual(@as(usize, 0), skippedCalls(0));
    try std.testing.expectEqual(@as(usize, 0), skippedCalls(MAX_CALLS));
    try std.testing.expectEqual(STEP, skippedCalls(MAX_CALLS + 1));
    try std.testing.expectEqual(STEP, skippedCalls(MAX_CALLS + STEP));
    try std.testing.expectEqual(2 * STEP, skippedCalls(MAX_CALLS + STEP + 1));
}
