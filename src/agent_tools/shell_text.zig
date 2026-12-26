//! Reading shell commands the way the agent tools need it: simple commands,
//! words, and which tool calls carry a command. Not a shell parser: it knows
//! quotes and separators, not substitutions or here-documents.
const std = @import("std");

const Allocator = std.mem.Allocator;

pub fn execCommand(name: []const u8, args: std.json.Value) ?[]const u8 {
    for ([_][]const u8{ "ssh_session_exec", "wsl_session_exec", "shell_exec" }) |tool| {
        if (std.mem.eql(u8, name, tool)) return stringArg(args, "command");
    }
    if (std.mem.eql(u8, name, "terminal_repl_exec")) return stringArg(args, "code");
    return null;
}

pub fn stringArg(args: std.json.Value, name: []const u8) ?[]const u8 {
    if (args != .object) return null;
    const value = args.object.get(name) orelse return null;
    return if (value == .string and value.string.len > 0) value.string else null;
}

pub fn isAssignment(word: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, word, '=') orelse return false;
    if (eq == 0 or std.ascii.isDigit(word[0])) return false;
    for (word[0..eq]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

pub fn baseName(word: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, word, '/') orelse return word;
    return word[slash + 1 ..];
}

pub fn unquote(arena: Allocator, word: []const u8) ![]const u8 {
    if (std.mem.indexOfAny(u8, word, "'\"") == null and !std.mem.startsWith(u8, word, "$HOME/")) return word;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (word) |c| if (c != '\'' and c != '"') try out.append(arena, c);
    if (std.mem.startsWith(u8, out.items, "$HOME/")) return arena.print("~{s}", .{out.items["$HOME".len..]});
    return out.items;
}

/// Splits on `;`, `&&`, `||`, `|`, `&` and newlines outside quotes. A `&` that
/// belongs to a redirection (`2>&1`, `&>`) does not split.
pub const Segments = struct {
    text: []const u8,
    at: usize = 0,

    pub fn next(self: *Segments) ?[]const u8 {
        while (self.at < self.text.len) {
            const start = self.at;
            var quote: u8 = 0;
            while (self.at < self.text.len) : (self.at += 1) {
                const c = self.text[self.at];
                if (quote != 0) {
                    if (c == quote) quote = 0;
                } else if (c == '\'' or c == '"') {
                    quote = c;
                } else if (c == '&') {
                    const before = if (self.at > start) self.text[self.at - 1] else 0;
                    const after = if (self.at + 1 < self.text.len) self.text[self.at + 1] else 0;
                    if (before != '>' and after != '>') break;
                } else if (c == ';' or c == '|' or c == '\n') break;
            }
            const segment = std.mem.trim(u8, self.text[start..self.at], " \t\r");
            self.at += 1;
            if (segment.len > 0) return segment;
        }
        return null;
    }
};

/// Whitespace-separated words; quoted text stays in one word.
pub const Words = struct {
    text: []const u8,
    at: usize = 0,

    pub fn next(self: *Words) ?[]const u8 {
        while (self.at < self.text.len and std.ascii.isWhitespace(self.text[self.at])) self.at += 1;
        const start = self.at;
        var quote: u8 = 0;
        while (self.at < self.text.len) : (self.at += 1) {
            const c = self.text[self.at];
            if (quote != 0) {
                if (c == quote) quote = 0;
            } else if (c == '\'' or c == '"') {
                quote = c;
            } else if (std.ascii.isWhitespace(c)) break;
        }
        return if (self.at > start) self.text[start..self.at] else null;
    }
};

pub fn containsAny(text: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| if (std.mem.indexOf(u8, text, needle) != null) return true;
    return false;
}

pub fn containsText(list: []const []const u8, text: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, text)) return true;
    return false;
}

pub const inList = struct {
    fn f(word: []const u8, list: []const []const u8) bool {
        return containsText(list, word);
    }
}.f;

test "shell text: separators inside quotes and redirections do not split" {
    var segments = Segments{ .text = "cd ~/a && echo 'x; y' 2>&1 | tail -3; b &" };
    for ([_][]const u8{ "cd ~/a", "echo 'x; y' 2>&1", "tail -3", "b" }) |expected| {
        try std.testing.expectEqualStrings(expected, segments.next().?);
    }
    try std.testing.expect(segments.next() == null);
    var words = Words{ .text = " conda install 'blast >=2' " };
    for ([_][]const u8{ "conda", "install", "'blast >=2'" }) |expected| {
        try std.testing.expectEqualStrings(expected, words.next().?);
    }
}
