//! The `key = value` text of a config file: reading one line, and changing
//! settings while leaving comments and everything else as it was.
//!
//! Pure, and apart from config.zig so that `wisptermctl` can change a setting
//! without linking what the settings are for.
const std = @import("std");

pub const Setting = struct { key: []const u8, value: []const u8 };

/// The setting a line makes, or null for a comment, a blank line or a line
/// that is not one.
pub fn parseLine(line: []const u8) ?Setting {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (trimmed.len == 0 or trimmed[0] == '#') return null;
    const eq_pos = std.mem.indexOfScalar(u8, trimmed, '=') orelse return null;
    return .{
        .key = std.mem.trim(u8, trimmed[0..eq_pos], " \t"),
        .value = stripQuotes(stripInlineComment(std.mem.trim(u8, trimmed[eq_pos + 1 ..], " \t"))),
    };
}

/// The value `key` ends up with: the last line that sets it wins.
pub fn getValue(content: []const u8, key: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const setting = parseLine(line) orelse continue;
        if (std.mem.eql(u8, setting.key, key)) found = setting.value;
    }
    return found;
}

/// Pure: return a copy of `content` with `key`'s active value set to `value`.
/// The first active occurrence is rewritten in place and any later duplicate
/// occurrences are dropped, so the value the loader applies matches what was just
/// set — config keys are last-wins during load, so without dropping duplicates a
/// file with two active `font-size` lines would keep applying the second one and
/// the Settings page (which only rewrote the first) would appear to do nothing.
/// Comments and unrelated lines are preserved; the line is appended if the key is
/// absent. Caller owns the returned slice.
pub fn setValue(allocator: std.mem.Allocator, content: []const u8, key: []const u8, value: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);

    var replaced = false;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (lineSetsKey(line, key)) {
            if (!replaced) {
                try out.print(allocator, "{s} = {s}\n", .{ key, value });
                replaced = true;
            }
            // Drop later duplicate active lines for the same key.
        } else if (line.len > 0 or lines.peek() != null) {
            // Blank lines are kept (they separate the template's sections);
            // only the empty piece after the file's final newline is skipped.
            try out.appendSlice(allocator, line);
            try out.append(allocator, '\n');
        }
    }

    if (!replaced) {
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') {
            try out.append(allocator, '\n');
        }
        try out.print(allocator, "{s} = {s}\n", .{ key, value });
    }

    return out.toOwnedSlice(allocator);
}

/// Pure: return a copy of `content` with active `key = value` lines for any of
/// `keys` removed. Comments and unrelated lines are preserved. Caller owns the
/// returned slice.
pub fn removeKeys(allocator: std.mem.Allocator, content: []const u8, keys: []const []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);

    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        var should_remove = false;
        for (keys) |key| {
            if (lineSetsKey(line, key)) {
                should_remove = true;
                break;
            }
        }
        if (!should_remove and (line.len > 0 or lines.peek() != null)) {
            try out.appendSlice(allocator, line);
            try out.append(allocator, '\n');
        }
    }

    return out.toOwnedSlice(allocator);
}

/// Whether `line` is an active (not commented out) `key = ...`.
pub fn lineSetsKey(line: []const u8, key: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (trimmed.len == 0 or trimmed[0] == '#') return false;
    const eq_pos = std.mem.indexOf(u8, trimmed, "=") orelse return false;
    const lhs = std.mem.trim(u8, trimmed[0..eq_pos], " \t");
    return std.mem.eql(u8, lhs, key);
}

fn stripQuotes(s: []const u8) []const u8 {
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') return s[1 .. s.len - 1];
    return s;
}

fn stripInlineComment(s: []const u8) []const u8 {
    var in_quotes = false;
    var escaped = false;
    for (s, 0..) |ch, i| {
        if (in_quotes and ch == '\\' and !escaped) {
            escaped = true;
            continue;
        }
        if (ch == '"' and !escaped) {
            in_quotes = !in_quotes;
        } else if (ch == '#' and !in_quotes and i > 0 and std.ascii.isWhitespace(s[i - 1])) {
            return std.mem.trimEnd(u8, s[0..i], " \t");
        }
        escaped = false;
    }
    return s;
}

// ---- tests ----
const t = std.testing;

test "the last active line sets the value, without its quotes or comment" {
    const content =
        \\# remote-enabled = true
        \\remote-enabled = false
        \\remote-server-url = "https://relay.test/#a"   # mine
        \\remote-enabled=true
        \\not a setting
    ;
    try t.expectEqualStrings("true", getValue(content, "remote-enabled").?);
    try t.expectEqualStrings("https://relay.test/#a", getValue(content, "remote-server-url").?);
    try t.expect(getValue(content, "remote-device-name") == null);
}

test "what setValue writes, getValue reads back" {
    const once = try setValue(t.allocator, "# mine\nfont-size = 13", "remote-enabled", "true");
    defer t.allocator.free(once);
    try t.expectEqualStrings("# mine\nfont-size = 13\nremote-enabled = true\n", once);
    try t.expectEqualStrings("true", getValue(once, "remote-enabled").?);
}
