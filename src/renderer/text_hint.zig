//! Frame-local reveal of ellipsized UI labels. No window or renderer imports:
//! the host supplies the pointer, the text renderer offers clipped labels,
//! and the frame tail paints a wrapped hint. It never changes application data.
const std = @import("std");

/// Screen area of a clipped label, bottom-left origin.
const Region = struct { x: f32, y: f32, w: f32, h: f32 };

/// Clipped labels remembered per frame. A label past the limit still gets its
/// hint, but only on the next frame drawn for another reason.
const MAX_REGIONS = 256;

pub const State = struct {
    mouse_x: f32 = -1,
    mouse_y: f32 = -1,
    width: f32 = 0,
    height: f32 = 0,
    anchor_y: f32 = 0,
    /// Preferred bottom limit for the hint, so it does not cover the rows
    /// next to its label (see `offerAbove`).
    above_y: ?f32 = null,
    regions: [MAX_REGIONS]Region = undefined,
    region_count: usize = 0,
    text: [8192]u8 = undefined,
    len: usize = 0,

    pub fn begin(self: *State, width: f32, height: f32, mouse_x: f32, mouse_y: f32) void {
        self.width = width;
        self.height = height;
        self.mouse_x = mouse_x;
        self.mouse_y = mouse_y;
        self.clear();
    }

    /// Drop everything offered so far: a modal now covers those labels.
    pub fn clear(self: *State) void {
        self.len = 0;
        self.region_count = 0;
    }

    pub fn offer(self: *State, text: []const u8, x: f32, y: f32, w: f32, h: f32) void {
        self.offerParts(&.{text}, .{ .x = x, .y = y, .w = w, .h = h }, null);
    }

    /// Offer a label made of consecutive `parts` whose hint should sit above
    /// `above_y` (e.g. the top of the card that holds the label) when it fits.
    pub fn offerAbove(self: *State, parts: []const []const u8, x: f32, y: f32, w: f32, h: f32, above_y: f32) void {
        self.offerParts(parts, .{ .x = x, .y = y, .w = w, .h = h }, above_y);
    }

    fn offerParts(self: *State, parts: []const []const u8, region: Region, above_y: ?f32) void {
        if (region.w <= 0) return;
        if (self.region_count < self.regions.len) {
            self.regions[self.region_count] = region;
            self.region_count += 1;
        }
        if (!contains(region, self.mouse_x, self.mouse_y)) return;
        // Later labels win, matching painter order. Copy stack-backed strings.
        self.len = 0;
        for (parts) |part| {
            const room = self.text.len - self.len;
            var len = @min(part.len, room);
            while (len < part.len and len > 0 and (part[len] & 0xc0) == 0x80) len -= 1;
            @memcpy(self.text[self.len..][0..len], part[0..len]);
            self.len += len;
            if (len < part.len) break;
        }
        self.anchor_y = region.y;
        self.above_y = above_y;
    }

    /// Whether a pointer now at (`mouse_x`, `mouse_y`) is on a different
    /// clipped label than in the last frame, so the hint must be redrawn.
    pub fn pointerChangedLabel(self: *const State, mouse_x: f32, mouse_y: f32) bool {
        return self.regionAt(mouse_x, mouse_y) != self.regionAt(self.mouse_x, self.mouse_y);
    }

    fn regionAt(self: *const State, x: f32, y: f32) ?usize {
        var i = self.region_count;
        while (i > 0) {
            i -= 1;
            if (contains(self.regions[i], x, y)) return i;
        }
        return null;
    }

    fn contains(r: Region, x: f32, y: f32) bool {
        return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
    }
};

// Like the glyph atlas, this state belongs to the window's render thread.
pub threadlocal var current: State = .{};

pub const Line = struct { start: usize, end: usize };
pub const Layout = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    line_h: f32,
    lines: [64]Line = undefined,
    count: usize = 0,
};

pub fn layout(state: *const State, cell_h: f32, advance: *const fn (u32) f32) ?Layout {
    if (state.len == 0 or state.width < 64 or state.height < cell_h + 48) return null;
    const text = state.text[0..state.len];
    const view = std.unicode.Utf8View.init(text) catch return null;
    var measure_it = view.iterator();
    var measured: f32 = 0;
    while (measure_it.nextCodepoint()) |cp| measured += advance(cp);
    const w = @min(state.width - 32, @min(720, @max(160, measured + 24)));
    const line_h = cell_h + 6;
    const max_lines: usize = @intFromFloat(@min(64, @floor((state.height - 48) / line_h)));
    var result = Layout{ .x = 0, .y = 0, .w = w, .h = 0, .line_h = line_h };
    var it = view.iterator();
    var start: usize = 0;
    var line_w: f32 = 0;
    while (it.i < text.len and result.count < max_lines) {
        const before = it.i;
        const cp = it.nextCodepoint().?;
        const glyph_w = advance(cp);
        if (cp == '\n' or (line_w + glyph_w > w - 24 and before > start)) {
            result.lines[result.count] = .{ .start = start, .end = before };
            result.count += 1;
            start = if (cp == '\n') it.i else before;
            line_w = 0;
        }
        if (cp != '\n') line_w += glyph_w;
    }
    if (start < text.len and result.count < max_lines) {
        result.lines[result.count] = .{ .start = start, .end = text.len };
        result.count += 1;
    }
    if (result.count == 0) return null;
    result.h = @as(f32, @floatFromInt(result.count)) * line_h + 16;
    result.x = @max(16, @min(state.mouse_x, state.width - w - 16));
    if (state.above_y) |above_y| {
        if (above_y + 8 + result.h <= state.height - 16) {
            result.y = @max(16, above_y + 8);
            return result;
        }
    }
    const below = state.anchor_y - result.h - 8;
    result.y = @max(16, @min(if (below >= 16) below else state.anchor_y + cell_h + 8, state.height - result.h - 16));
    return result;
}

fn testAdvance(cp: u32) f32 {
    return if (cp < 128) 10 else 20;
}

test "hint owns the hovered text and clears at the next frame or modal" {
    var state = State{};
    state.begin(600, 400, 40, 50);
    var text = [_]u8{ 'l', 'o', 'n', 'g' };
    state.offer(&text, 20, 40, 100, 20);
    text[0] = 'X';
    try std.testing.expectEqualStrings("long", state.text[0..state.len]);
    state.offer("elsewhere", 200, 40, 100, 20);
    try std.testing.expectEqualStrings("long", state.text[0..state.len]);
    state.clear();
    try std.testing.expectEqual(@as(usize, 0), state.len);
    state.offer("again", 20, 40, 100, 20);
    state.begin(600, 400, 0, 0);
    try std.testing.expectEqual(@as(usize, 0), state.len);
}

test "wrapped Chinese and model names stay inside narrow viewport gutters" {
    var state = State{};
    state.begin(260, 240, 230, 30);
    const text = "浏览 Codex / Claude Code 会话，完整说明与模型名称";
    state.offer(text, 20, 20, 220, 20);
    const result = layout(&state, 20, testAdvance).?;
    try std.testing.expect(result.count > 1);
    try std.testing.expect(result.x >= 16 and result.x + result.w <= 244);
    try std.testing.expect(result.y >= 16 and result.y + result.h <= 224);
    var end: usize = 0;
    for (result.lines[0..result.count]) |line| {
        try std.testing.expectEqual(end, line.start);
        try std.testing.expect(std.unicode.utf8ValidateSlice(text[line.start..line.end]));
        end = line.end;
    }
    try std.testing.expectEqual(text.len, end);
}

test "moving onto, between and off clipped labels asks for a frame" {
    var state = State{};
    state.begin(600, 400, 300, 300);
    state.offer("first", 20, 40, 100, 20);
    state.offer("second", 20, 60, 100, 20);
    try std.testing.expectEqual(@as(usize, 0), state.len);
    try std.testing.expect(!state.pointerChangedLabel(310, 300));
    try std.testing.expect(state.pointerChangedLabel(30, 45));

    // That frame paints with the pointer on the first label.
    state.begin(600, 400, 30, 45);
    state.offer("first", 20, 40, 100, 20);
    state.offer("second", 20, 60, 100, 20);
    try std.testing.expectEqualStrings("first", state.text[0..state.len]);
    try std.testing.expect(!state.pointerChangedLabel(80, 50));
    try std.testing.expect(state.pointerChangedLabel(30, 65));
    // The pointer left the window.
    try std.testing.expect(state.pointerChangedLabel(-1, 401));

    // Labels behind a modal no longer react.
    state.clear();
    try std.testing.expect(!state.pointerChangedLabel(30, 65));
}

test "a card row's hint joins its parts and stays above the card" {
    var state = State{};
    state.begin(600, 400, 40, 50);
    state.offerAbove(&.{ "2. ", "标签", " — ", "说明" }, 20, 40, 300, 20, 160);
    try std.testing.expectEqualStrings("2. 标签 — 说明", state.text[0..state.len]);
    const above = layout(&state, 20, testAdvance).?;
    try std.testing.expectEqual(@as(f32, 168), above.y);

    // No room above the card: fall back to the usual placement in the window.
    state.offerAbove(&.{"text"}, 20, 40, 300, 20, 380);
    const fallback = layout(&state, 20, testAdvance).?;
    try std.testing.expect(fallback.y >= 16 and fallback.y + fallback.h <= 384);

    // A later plain label does not inherit the card placement.
    state.offer("plain", 20, 40, 100, 20);
    try std.testing.expect(state.above_y == null);
}
