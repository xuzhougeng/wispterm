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
const RequestMessage = @import("protocol.zig").RequestMessage;

/// Live tool output is separate from the short replays in later turns.
/// Allow sixteen default-sized results, or one much larger document. This
/// bounds bytes of tool text only, not the provider's token count.
pub const LIVE_RESULT_BYTES = 256 * 1024;

/// Result text kept per call. The tail gets most of it: terminal output ends
/// with what matters.
pub const MAX_RESULT_BYTES: usize = 1200;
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
    return shorten(allocator, text, MAX_RESULT_BYTES + OMITTED.len);
}

/// Mutate only the agent loop's owned transcript. Keep all call IDs, JSON
/// arguments and result pairs intact, even for a parallel batch. Reserve
/// space for older results before spending the rest on the newest first.
pub fn boundLiveResults(allocator: std.mem.Allocator, messages: []RequestMessage, budget: usize) !bool {
    var total: usize = 0;
    var count: usize = 0;
    for (messages) |msg| {
        if (msg.role != .tool) continue;
        total += msg.content.len;
        count += 1;
    }
    if (total <= budget) return false;

    const share = @min(MAX_RESULT_BYTES, budget / 2 / count);
    var reserved: usize = 0;
    for (messages) |msg| {
        if (msg.role == .tool) reserved += @min(share, msg.content.len);
    }
    var remaining = budget;
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        const msg = &messages[i];
        if (msg.role != .tool) continue;
        reserved -= @min(share, msg.content.len);
        const limit = remaining - reserved;
        if (msg.content.len > limit) {
            const replacement = try shorten(allocator, msg.content, limit);
            allocator.free(msg.content);
            msg.content = replacement;
        }
        remaining -= msg.content.len;
    }
    return true;
}

fn shorten(allocator: std.mem.Allocator, text: []const u8, limit: usize) ![]u8 {
    if (limit < OMITTED.len) return allocator.dupe(u8, if (limit >= 5) "[...]" else "");
    const keep = limit - OMITTED.len;
    std.debug.assert(text.len > keep);
    var head = keep / 4;
    while (head > 0 and isContinuation(text[head])) head -= 1;
    var tail = text.len - (keep - keep / 4);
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

test "live budget shortens a multi-megabyte result on UTF-8 boundaries" {
    const a = std.testing.allocator;
    const large = try a.alloc(u8, 3 * 1024 * 1024);
    for (0..large.len / 3) |i| @memcpy(large[i * 3 ..][0..3], "页");
    var messages = [_]RequestMessage{.{ .role = .tool, .content = large }};
    defer a.free(messages[0].content);
    try std.testing.expect(try boundLiveResults(a, &messages, LIVE_RESULT_BYTES));
    const shortened = messages[0].content;
    try std.testing.expect(shortened.len <= LIVE_RESULT_BYTES);
    try std.testing.expect(std.unicode.utf8ValidateSlice(shortened));
    try std.testing.expect(std.mem.indexOf(u8, shortened, OMITTED) != null);
    try std.testing.expect(!try boundLiveResults(a, &messages, LIVE_RESULT_BYTES));
}

test "live budget keeps recent output and parallel call identities, leaving user text alone" {
    const a = std.testing.allocator;
    const old = try a.alloc(u8, 8000);
    @memset(old, 'x');
    var calls = [_]@import("protocol.zig").ToolCall{
        .{ .id = @constCast("a"), .name = @constCast("read_file"), .arguments = @constCast("{}") },
        .{ .id = @constCast("b"), .name = @constCast("read_file"), .arguments = @constCast("{}") },
    };
    var messages = [_]RequestMessage{
        .{ .role = .user, .content = @constCast("read both") },
        .{ .role = .assistant, .content = @constCast(""), .tool_calls = &calls },
        .{ .role = .tool, .tool_call_id = calls[0].id, .content = old },
        .{ .role = .tool, .tool_call_id = calls[1].id, .content = try a.dupe(u8, "latest output") },
    };
    defer a.free(messages[2].content);
    defer a.free(messages[3].content);
    try std.testing.expect(try boundLiveResults(a, &messages, 4096));
    try std.testing.expect(messages[2].content.len + messages[3].content.len <= 4096);
    try std.testing.expectEqualStrings("latest output", messages[3].content);
    try std.testing.expectEqualStrings("read both", messages[0].content);
    for (messages[1].tool_calls.?, messages[2..]) |call, msg| {
        try std.testing.expectEqualStrings(call.id, msg.tool_call_id.?);
        try std.testing.expectEqualStrings("{}", call.arguments);
    }
}
