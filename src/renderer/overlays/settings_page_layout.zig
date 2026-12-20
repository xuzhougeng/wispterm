//! Pure layout math for the full-page Settings tab.
//!
//! The page uses a full workbench structure: a compact category rail on the
//! left and an aligned settings list in the content region. The list is not a
//! floating card; Settings is a persistent tab rather than a nested dialog.

const std = @import("std");
const ui_patterns = @import("../ui_patterns.zig");

pub const Input = struct {
    window_height: f32,
    top_offset: f32,
    content_x: f32,
    content_width: f32,
    cell_height: f32,
    focus_index: usize,
    row_count: usize,
    category_count: usize,
    /// The first row the list showed last time, when the caller keeps it: the
    /// list then moves only as far as the focused row needs. Without it the
    /// place follows from the focus alone.
    first_row: ?usize = null,
};

pub const Rect = struct {
    x: f32,
    top_px: f32,
    w: f32,
    h: f32,

    pub fn contains(self: Rect, x: f32, y: f32) bool {
        return x >= self.x and x < self.x + self.w and
            y >= self.top_px and y < self.top_px + self.h;
    }
};

pub const FontControl = enum { minus, plus };

pub const HorizontalSlot = struct {
    x: f32,
    w: f32,

    pub fn contains(self: HorizontalSlot, x: f32) bool {
        return x >= self.x and x < self.x + self.w;
    }
};

pub const FontAdjuster = struct {
    minus: HorizontalSlot,
    value: HorizontalSlot,
    plus: HorizontalSlot,
};

pub const VisibleRow = struct {
    visible_index: usize,
    top_px: f32,
    gl_y: f32,
};

pub const Layout = struct {
    page_x: f32,
    page_top_px: f32,
    page_w: f32,
    page_h: f32,
    nav_w: f32,
    nav_title_top_px: f32,
    nav_label_top_px: f32,
    nav_item_top_px: f32,
    nav_item_h: f32,
    category_count: usize,
    content_x: f32,
    content_w: f32,
    row_top_px: f32,
    row_h: f32,
    visible_rows: usize,
    scroll: usize,
    row_count: usize,
    font_adjuster: FontAdjuster,

    pub fn categoryAt(self: Layout, x: f32, y: f32) ?usize {
        const rect = Rect{
            .x = self.page_x + 14,
            .top_px = self.nav_item_top_px,
            .w = @max(1, self.nav_w - 28),
            .h = self.nav_item_h * @as(f32, @floatFromInt(self.category_count)),
        };
        if (!rect.contains(x, y)) return null;
        const idx: usize = @intFromFloat(@floor((y - rect.top_px) / self.nav_item_h));
        return if (idx < self.category_count) idx else null;
    }

    pub fn rowAt(self: Layout, x: f32, y: f32) ?usize {
        if (x < self.content_x or x >= self.content_x + self.content_w) return null;
        if (y < self.row_top_px) return null;
        const visible_index: usize = @intFromFloat(@floor((y - self.row_top_px) / self.row_h));
        if (visible_index >= self.visible_rows) return null;
        const row_index = visible_index + self.scroll;
        return if (row_index < self.row_count) row_index else null;
    }

    pub fn visibleRow(self: Layout, window_height: f32, row_index: usize) ?VisibleRow {
        if (row_index < self.scroll) return null;
        const visible_index = row_index - self.scroll;
        if (visible_index >= self.visible_rows) return null;
        const row_y = @round(@as(f32, @floatFromInt(visible_index)) * self.row_h);
        const top_px = self.row_top_px + row_y;
        return .{
            .visible_index = visible_index,
            .top_px = top_px,
            .gl_y = @round(window_height - top_px - self.row_h),
        };
    }

    pub fn fontControlAt(self: Layout, x: f32) ?FontControl {
        if (self.font_adjuster.minus.contains(x)) return .minus;
        if (self.font_adjuster.plus.contains(x)) return .plus;
        return null;
    }

    pub fn focusVisible(self: Layout, focus_index: usize) bool {
        return focus_index >= self.scroll and focus_index < self.scroll + self.visible_rows;
    }
};

fn textHeight(cell_height: f32) f32 {
    return @max(1.0, cell_height);
}

pub fn settingsRowHeight(cell_height: f32) f32 {
    // Two full text lines (title + description) plus breathing room. The UI
    // font follows the configured terminal size, so a fixed 58px row overlaps
    // badly at larger, perfectly valid font sizes.
    return @round(@max(82.0, textHeight(cell_height) * 2.0 + 32.0));
}

pub fn rowCapacity(content_height: f32, base_h: f32, row_h: f32, row_count: usize) usize {
    if (row_count == 0) return 0;
    const usable_h = @max(row_h, content_height - base_h);
    const count: usize = @intFromFloat(@max(1.0, @floor(usable_h / row_h)));
    return @min(count, row_count);
}

pub fn firstVisibleRow(focus_index: usize, visible_rows: usize, row_count: usize) usize {
    if (visible_rows == 0 or row_count <= visible_rows) return 0;
    const focus = @min(focus_index, row_count - 1);
    if (focus < visible_rows) return 0;
    return @min(focus - visible_rows + 1, row_count - visible_rows);
}

/// The first row to show for a list that keeps still: it starts where it did,
/// and moves only as far as it takes to bring the focused row back into view.
pub fn keepRowInView(first_row: usize, focus_index: usize, visible_rows: usize, row_count: usize) usize {
    if (visible_rows == 0 or row_count <= visible_rows) return 0;
    const focus = @min(focus_index, row_count - 1);
    const first = @min(first_row, row_count - visible_rows);
    if (focus < first) return focus;
    if (focus >= first + visible_rows) return focus - visible_rows + 1;
    return first;
}

/// Strip the decorative symbols from the legacy settings-row value. Rendering
/// owns the minus/value/plus slots independently so a width limit can never
/// clip one of the two controls (issue #616).
pub fn fontAdjusterValue(value: []const u8) []const u8 {
    return std.mem.trim(u8, value, "-+ \t");
}

fn computeFontAdjuster(content_x: f32, content_w: f32, cell_height: f32) FontAdjuster {
    const side_margin = @min(18.0, @max(0.0, content_w * 0.08));
    const available_w = @max(1.0, content_w - side_margin * 2.0);
    const preferred_button_w = @round(@max(30.0, cell_height + 8.0));
    const preferred_value_w = @round(@max(44.0, cell_height * 2.25));
    const preferred_gap = @round(@max(8.0, cell_height * 0.35));
    const preferred_w = preferred_button_w * 2.0 + preferred_value_w + preferred_gap * 2.0;
    const scale = @min(1.0, available_w / preferred_w);
    const button_w = @max(1.0, @floor(preferred_button_w * scale));
    const value_w = @max(1.0, @floor(preferred_value_w * scale));
    const gap = @max(0.0, @floor(preferred_gap * scale));
    const group_w = button_w * 2.0 + value_w + gap * 2.0;
    const group_x = @round(content_x + content_w - side_margin - group_w);

    return .{
        .minus = .{ .x = group_x, .w = button_w },
        .value = .{ .x = group_x + button_w + gap, .w = value_w },
        .plus = .{ .x = group_x + button_w + gap + value_w + gap, .w = button_w },
    };
}

pub fn compute(input: Input) Layout {
    const page_w = @max(1.0, input.content_width);
    const page_h = @max(1.0, input.window_height - input.top_offset);
    const min_nav_w: f32 = if (page_w < 640) 148.0 else 190.0;
    const nav_w = @floor(@min(page_w * 0.4, @min(250.0, @max(min_nav_w, page_w * 0.23))));
    const main_w = @max(1.0, page_w - nav_w);
    const side_pad: f32 = @min(main_w * 0.1, if (main_w < 560) @as(f32, 20) else 44);
    // Keep the settings readable on ultra-wide displays without centering a
    // card inside the page. Anchoring this column to the rail makes the page
    // read as a workbench and leaves deliberate expansion space on the right.
    const content_w = @max(1.0, @min(1060.0, main_w - side_pad * 2));
    const content_x = @round(input.content_x + nav_w + side_pad);
    const nav_title_top_px = input.top_offset + 24;
    const nav_label_top_px = nav_title_top_px + textHeight(input.cell_height) + 10;
    const nav_item_top_px = nav_label_top_px + textHeight(input.cell_height) + 12;
    const nav_item_h = @round(@max(42.0, textHeight(input.cell_height) + 14.0));
    const row_h = settingsRowHeight(input.cell_height);
    const header_h = @round(@max(104.0, textHeight(input.cell_height) * 2.0 + 56.0));
    const bottom_pad: f32 = 24;
    // The footer is a persistent part of the Settings workbench, rather than
    // an overlay on the last row. Reserve its band here so short windows
    // scroll content above it instead of hiding the final control.
    const footer_h = ui_patterns.workbenchFooterHeight(input.cell_height);
    const content_h = @max(1.0, page_h - footer_h);
    const visible_rows = rowCapacity(content_h, header_h + bottom_pad, row_h, input.row_count);
    const scroll = if (input.first_row) |first|
        keepRowInView(first, input.focus_index, visible_rows, input.row_count)
    else
        firstVisibleRow(input.focus_index, visible_rows, input.row_count);

    return .{
        .page_x = input.content_x,
        .page_top_px = input.top_offset,
        .page_w = page_w,
        .page_h = page_h,
        .nav_w = nav_w,
        .nav_title_top_px = nav_title_top_px,
        .nav_label_top_px = nav_label_top_px,
        .nav_item_top_px = nav_item_top_px,
        .nav_item_h = nav_item_h,
        .category_count = input.category_count,
        .content_x = content_x,
        .content_w = content_w,
        .row_top_px = input.top_offset + header_h,
        .row_h = row_h,
        .visible_rows = visible_rows,
        .scroll = scroll,
        .row_count = input.row_count,
        .font_adjuster = computeFontAdjuster(content_x, content_w, input.cell_height),
    };
}

test "settings tab layout reserves a category rail and aligned content" {
    const layout = compute(.{
        .window_height = 900,
        .top_offset = 40,
        .content_x = 220,
        .content_width = 1180,
        .cell_height = 20,
        .focus_index = 0,
        .row_count = 5,
        .category_count = 4,
    });

    try std.testing.expect(layout.nav_w >= 190);
    try std.testing.expectEqual(layout.page_x + layout.nav_w + 44, layout.content_x);
    try std.testing.expect(layout.content_w <= 1060);
    try std.testing.expectEqual(@as(?usize, 1), layout.categoryAt(layout.page_x + 20, layout.nav_item_top_px + layout.nav_item_h + 2));
}

test "settings tab layout keeps focused rows visible in short windows" {
    const layout = compute(.{
        .window_height = 330,
        .top_offset = 40,
        .content_x = 0,
        .content_width = 800,
        .cell_height = 20,
        .focus_index = 4,
        .row_count = 5,
        .category_count = 3,
    });

    try std.testing.expect(layout.visible_rows >= 1);
    try std.testing.expect(layout.visible_rows < layout.row_count);
    try std.testing.expect(layout.focusVisible(4));
    const last = layout.visibleRow(330, layout.scroll + layout.visible_rows - 1).?;
    try std.testing.expect(last.top_px + layout.row_h <= 330 - ui_patterns.workbenchFooterHeight(20));
}

test "settings tab hit testing maps content rows and font buttons" {
    const layout = compute(.{
        .window_height = 700,
        .top_offset = 40,
        .content_x = 180,
        .content_width = 900,
        .cell_height = 20,
        .focus_index = 0,
        .row_count = 5,
        .category_count = 3,
    });

    try std.testing.expectEqual(@as(?usize, 0), layout.rowAt(layout.content_x + 8, layout.row_top_px + 2));
    try std.testing.expectEqual(FontControl.minus, layout.fontControlAt(layout.font_adjuster.minus.x + layout.font_adjuster.minus.w / 2).?);
    try std.testing.expectEqual(FontControl.plus, layout.fontControlAt(layout.font_adjuster.plus.x + layout.font_adjuster.plus.w / 2).?);
    try std.testing.expectEqual(@as(?FontControl, null), layout.fontControlAt(layout.font_adjuster.value.x + layout.font_adjuster.value.w / 2));
}

test "settings font adjuster keeps both controls visible at Retina UI scale" {
    const layout = compute(.{
        .window_height = 1166,
        .top_offset = 52,
        .content_x = 212,
        .content_width = 1910,
        .cell_height = 28,
        .focus_index = 1,
        .row_count = 6,
        .category_count = 3,
    });

    const control = layout.font_adjuster;
    try std.testing.expect(control.minus.x >= layout.content_x);
    try std.testing.expect(control.minus.x + control.minus.w <= control.value.x);
    try std.testing.expect(control.value.x + control.value.w <= control.plus.x);
    try std.testing.expect(control.plus.x + control.plus.w <= layout.content_x + layout.content_w);
    try std.testing.expectEqualStrings("12", fontAdjusterValue("-  12  +"));
}

test "settings category rail grows with large UI text" {
    const cell_height: f32 = 40;
    const layout = compute(.{
        .window_height = 1200,
        .top_offset = 58,
        .content_x = 220,
        .content_width = 1710,
        .cell_height = cell_height,
        .focus_index = 0,
        .row_count = 5,
        .category_count = 3,
    });

    try std.testing.expect(layout.nav_label_top_px >= layout.nav_title_top_px + cell_height);
    try std.testing.expect(layout.nav_item_top_px >= layout.nav_label_top_px + cell_height);
    try std.testing.expect(layout.nav_item_h >= cell_height + 14);
    try std.testing.expectEqual(@as(?usize, 0), layout.categoryAt(layout.page_x + 20, layout.nav_item_top_px + 2));
}

test "settings content remains within the page with narrow rails" {
    for ([_]f32{ 120, 240, 380, 580, 1000 }) |width| {
        const l = compute(.{
            .window_height = 600,
            .top_offset = 34,
            .content_x = 220,
            .content_width = width,
            .cell_height = 32,
            .focus_index = 0,
            .row_count = 5,
            .category_count = 3,
        });
        try std.testing.expect(l.nav_w < width);
        try std.testing.expect(l.content_x >= l.page_x + l.nav_w);
        try std.testing.expect(l.content_x + l.content_w <= l.page_x + width);
    }
}

test "a list that keeps its place moves only when the focused row leaves the view" {
    // Seven rows, four in view.
    try std.testing.expectEqual(@as(usize, 0), keepRowInView(0, 3, 4, 7));
    try std.testing.expectEqual(@as(usize, 1), keepRowInView(0, 4, 4, 7));
    try std.testing.expectEqual(@as(usize, 3), keepRowInView(0, 6, 4, 7));
    // Focusing another row that is in view leaves the list where it is: this
    // is what keeps a row under the pointer between two clicks.
    try std.testing.expectEqual(@as(usize, 3), keepRowInView(3, 5, 4, 7));
    try std.testing.expectEqual(@as(usize, 3), keepRowInView(3, 3, 4, 7));
    try std.testing.expectEqual(@as(usize, 2), keepRowInView(3, 2, 4, 7));
    // A place past the end (rows were removed) is pulled back.
    try std.testing.expectEqual(@as(usize, 1), keepRowInView(3, 4, 4, 5));
    // Everything fits, or nothing shows.
    try std.testing.expectEqual(@as(usize, 0), keepRowInView(3, 2, 7, 7));
    try std.testing.expectEqual(@as(usize, 0), keepRowInView(3, 2, 0, 7));
}

test "compute keeps the list where the caller says it was" {
    const base = Input{
        .window_height = 420,
        .top_offset = 34,
        .content_x = 0,
        .content_width = 900,
        .cell_height = 20,
        .focus_index = 5,
        .row_count = 7,
        .category_count = 4,
    };
    const derived = compute(base);
    try std.testing.expect(derived.visible_rows < 6);
    try std.testing.expectEqual(5 - derived.visible_rows + 1, derived.scroll);

    var kept = base;
    kept.first_row = derived.scroll;
    kept.focus_index = 4;
    try std.testing.expectEqual(derived.scroll, compute(kept).scroll);
    try std.testing.expect(compute(kept).scroll != compute(.{
        .window_height = 420,
        .top_offset = 34,
        .content_x = 0,
        .content_width = 900,
        .cell_height = 20,
        .focus_index = 4,
        .row_count = 7,
        .category_count = 4,
    }).scroll);
}
