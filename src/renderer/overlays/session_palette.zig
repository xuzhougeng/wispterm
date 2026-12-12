const std = @import("std");
const i18n = @import("../../i18n.zig");
const sessions = @import("../../command/agent_sessions.zig");
const geometry = @import("command_palette_layout.zig");
const Palette = @import("command_palette_state.zig").State;
const UiEffect = @import("../../appwindow/ui_effect.zig").UiEffect;

pub const Collect = *const fn (*sessions.List, []const u8) void;

pub fn refresh(list: *sessions.List, palette: *Palette, collect: ?Collect, reset: bool) UiEffect {
    if (!palette.visible or palette.mode != .agent_sessions) return .none;
    const before = list.fingerprint();
    const selected = if (reset) null else list.selected(palette.selected);
    list.clear();
    if (collect) |load| load(list, palette.filterSlice());
    palette.selected = if (selected) |target| list.find(target) orelse @min(palette.selected, list.len -| 1) else 0;
    return if (reset or before != list.fingerprint()) .repaint else .none;
}

const Color = [3]f32;

pub const Draw = struct {
    text: *const fn ([]const u8, f32, f32, Color, f32) void,
    columns: *const fn ([]const u8, []const u8, f32, f32, f32, Color, Color) void,
    quad: *const fn (f32, f32, f32, f32, Color, f32) void,
    highlight: *const fn (geometry.Layout, f32, f32, i64, f32, Color, f32) void,
    fg: Color,
    muted: Color,
    accent: Color,
    scale: f32,
    fade: f32,
    now_ms: i64,
    pad_x: f32,
    text_h: f32,
    window_height: f32,
};

pub fn render(list: *const sessions.List, palette: *const Palette, layout: geometry.Layout, first: usize, draw: Draw) void {
    const selected = list.position(palette.selected);
    const left = layout.box_x + draw.pad_x;
    const right = layout.box_x + layout.box_w - draw.pad_x;
    if (layout.session_footer) {
        const footer = geometry.rowSlot(layout, draw.window_height, layout.rendered_rows, draw.text_h);
        draw.quad(left, footer.row.y + footer.row.h, right - left, 1, draw.muted, 0.25 * draw.fade);
        draw.text(i18n.s().sessions_hint, left, footer.text_y, draw.muted, right - left);
    }
    if (list.len == 0) {
        const message = if (palette.filter_len == 0) i18n.s().sessions_empty else i18n.s().sessions_no_match;
        draw.text(message, left, geometry.emptyTextY(layout, draw.window_height, draw.text_h), draw.muted, right - left);
        return;
    }
    if (selected >= first and selected - first < layout.rendered_rows) {
        draw.highlight(layout, draw.window_height, draw.text_h, draw.now_ms, @floatFromInt(selected - first), draw.accent, 0.22 * draw.fade);
    }
    for (0..layout.rendered_rows) |offset| {
        const item = list.item(first + offset) orelse break;
        const slot = geometry.rowSlot(layout, draw.window_height, offset, draw.text_h);
        switch (item) {
            .header => |header| {
                var count_buf: [24]u8 = undefined;
                const count = std.mem.print(&count_buf, "{d}", .{header.count}) catch "";
                draw.columns(header.group.title(), count, left, right, slot.text_y, draw.accent, draw.accent);
            },
            .session => |session| {
                const row = session.row;
                const focus = first + offset == selected;
                const color = if (focus) draw.fg else draw.muted;
                const mark = if (row.state == .done) "✓" else "●";
                draw.text(mark, left, slot.text_y, if (focus) draw.accent else color, 20 * draw.scale);
                draw.columns(row.label(), row.status(), left + 22 * draw.scale, right, slot.text_y, draw.fg, color);
            },
        }
    }
}
