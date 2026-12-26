//! Replies the user can do nothing with: an empty one, text without meaning,
//! and a request that is longer than the model can read.
const std = @import("std");

const Allocator = std.mem.Allocator;

pub const NUDGE =
    "[WispTerm] Your last reply was empty or not readable, so the user has no answer. " ++
    "Answer the user now: what you did, the result, and how to use it. " ++
    "If the work is not finished, continue it. Do not mention this message.";

/// Below the reply, or instead of an empty one.
pub fn allocWithNotice(allocator: Allocator, reply: []const u8, notice: []const u8) ![]u8 {
    if (std.mem.trim(u8, reply, " \t\r\n").len == 0) return allocator.print("> **WispTerm:** {s}", .{notice});
    // An error of the service comes after the explanation.
    if (reply[0] == '{') return allocator.print("> **WispTerm:** {s}\n\n{s}", .{ notice, reply });
    return allocator.print("{s}\n\n> **WispTerm:** {s}", .{ reply, notice });
}

/// Mostly punctuation, as from a model that lost its thread. Only plain prose
/// is judged: with code, tables or another script in it, the text has content.
pub fn isGarbled(reply: []const u8) bool {
    var visible: usize = 0;
    var symbols: usize = 0;
    for (reply) |c| {
        if (c == '`' or c >= 0x80) return false;
        if (std.ascii.isWhitespace(c)) continue;
        visible += 1;
        if (std.mem.indexOfScalar(u8, "<>/\\|(){}[]%$#@^~=+*_&;", c) != null) symbols += 1;
    }
    return visible >= 24 and symbols * 5 >= visible * 2 and std.mem.indexOf(u8, reply, "|--") == null;
}

/// Whether an error of the service says that the request was too long. Services
/// word it differently and few have a code for it.
pub fn isTooLong(message: []const u8) bool {
    var buf: [2048]u8 = undefined;
    const text = std.ascii.lowerString(&buf, message[0..@min(message.len, buf.len)]);
    for ([_][]const u8{
        "context_length",     "context length",    "context size", "context_size",          "context window",        "maximum context",
        "prompt is too long", "input is too long", "input length", "maximum prompt length", "too many input tokens",
    }) |sign| if (std.mem.indexOf(u8, text, sign) != null) return true;
    return false;
}

test "unusable reply: text without meaning" {
    try std.testing.expect(isGarbled("% (01</<></></>\n\n>  /1/x</>>/w7x to / / file/tools/d to file /./xxx200x/x50 to"));
    for ([_][]const u8{
        "",                                           "OK :)",                              "Done. It is in /home/me/soft/bin/nextflow and /home/me/soft/lib.",   "https://a.org/b/c?d=1&e=2&f=3",
        "已安装 </></></></></></></></></>",
        "| a | b |\n|---|---|\n| 1 | 2 |\n| 3 | 4 |", "```\n<<<>>>///<<<>>>///<<<>>>\n```", "- **Version**: 24.10.4\n- **Path**: ~/bin/nextflow\n- **Java**: 21",
    }) |reply| try std.testing.expect(!isGarbled(reply));
}

test "unusable reply: a request that was too long" {
    for ([_][]const u8{
        "{\"error\":{\"code\":400,\"message\":\"request (69441 tokens) exceeds the available context size (65536 tokens), try increasing it\",\"type\":\"exceed_context_size_error\"}}",
        "This model's maximum context length is 131072 tokens.",
        "prompt is too long: 210000 tokens > 200000 maximum",
    }) |message| try std.testing.expect(isTooLong(message));
    try std.testing.expect(!isTooLong("{\"error\":\"insufficient balance\"}"));
}
