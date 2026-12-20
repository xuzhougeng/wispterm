//! What is drawn over a tab's split panes: the dividers between them and the
//! dot that marks a pane with a running agent. Stateless; the caller passes
//! the content rectangle and the configured divider look.
const std = @import("std");
const TabState = @import("../../appwindow/tab.zig").TabState;
const titlebar = @import("../titlebar.zig");
const ui_pipeline = @import("../ui_pipeline.zig");

/// The area the panes share, in framebuffer pixels from the top left.
pub const Content = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    /// Framebuffer height: quads are placed from the bottom up.
    window_height: f32,
};

/// Render split dividers between panes in the active tab.
/// If split-divider-color is configured, uses that color (solid).
/// Otherwise uses scrollbar-style rendering: black with alpha transparency.
pub fn renderSplitDividers(allocator: std.mem.Allocator, active_tab: *const TabState, content: Content, divider_width: i32, divider_color: ?[3]f32) void {
    if (!active_tab.tree.isSplit()) return;

    // Get spatial representation
    var spatial = active_tab.tree.spatial(allocator) catch return;
    defer spatial.deinit(allocator);

    // Check if custom color is configured
    const use_custom_color = divider_color != null;
    const custom_color = divider_color orelse .{ 0, 0, 0 };
    // Default alpha - similar to scrollbar thumb (0.45) but slightly less prominent
    const default_alpha: f32 = 0.35;

    // Walk the tree nodes and draw dividers for each split
    for (active_tab.tree.nodes, 0..) |node, i| {
        switch (node) {
            .leaf => {},
            .split => |s| {
                const slot = spatial.slots[i];
                const slot_x: f32 = @as(f32, @floatCast(slot.x)) * @as(f32, @floatFromInt(content.w)) + @as(f32, @floatFromInt(content.x));
                const slot_y: f32 = @as(f32, @floatCast(slot.y)) * @as(f32, @floatFromInt(content.h)) + @as(f32, @floatFromInt(content.y));
                const slot_w: f32 = @as(f32, @floatCast(slot.width)) * @as(f32, @floatFromInt(content.w));
                const slot_h: f32 = @as(f32, @floatCast(slot.height)) * @as(f32, @floatFromInt(content.h));

                switch (s.layout) {
                    .horizontal => {
                        // Vertical divider at ratio position
                        const div_x = slot_x + slot_w * @as(f32, @floatCast(s.ratio)) - @as(f32, @floatFromInt(@divTrunc(divider_width, 2)));
                        const div_y = content.window_height - slot_y - slot_h;
                        if (use_custom_color) {
                            ui_pipeline.fillQuad(div_x, div_y, @floatFromInt(divider_width), slot_h, custom_color);
                        } else {
                            ui_pipeline.fillQuadAlpha(div_x, div_y, @floatFromInt(divider_width), slot_h, .{ 0, 0, 0 }, default_alpha);
                        }
                    },
                    .vertical => {
                        // Horizontal divider at ratio position
                        const div_x = slot_x;
                        const div_y = content.window_height - slot_y - slot_h * @as(f32, @floatCast(s.ratio)) - @as(f32, @floatFromInt(@divTrunc(divider_width, 2)));
                        if (use_custom_color) {
                            ui_pipeline.fillQuad(div_x, div_y, slot_w, @floatFromInt(divider_width), custom_color);
                        } else {
                            ui_pipeline.fillQuadAlpha(div_x, div_y, slot_w, @floatFromInt(divider_width), .{ 0, 0, 0 }, default_alpha);
                        }
                    },
                }
            },
        }
    }
}

/// Draw a small filled dot at the top-right corner of each split pane that has
/// a visible agent running. The dot is colored by agentBadgeColor(state) and is
/// additive — it does not replace the existing focused-surface titlebar badge.
///
/// Coordinate system: OpenGL Y=0 is bottom. content_x/y/w/h are in framebuffer
/// pixels (same as renderSplitDividers). window_height is the framebuffer height.
pub fn renderPaneAgentDots(allocator: std.mem.Allocator, active_tab: *const TabState, content: Content) void {
    if (!active_tab.tree.isSplit()) {
        // Single-pane tab — no per-pane dot needed (focused badge in titlebar covers it).
        return;
    }

    var spatial = active_tab.tree.spatial(allocator) catch return;
    defer spatial.deinit(allocator);

    const dot_size: f32 = 6; // diameter of the dot square
    const dot_margin: f32 = 4; // inset from the pane corner

    var it = active_tab.tree.surfaces();
    while (it.next()) |entry| {
        const det = entry.surface.agent_detection;
        if (!det.visible()) continue;

        const idx = @backingInt(entry.handle);
        if (idx >= spatial.slots.len) continue;
        const slot = spatial.slots[idx];

        // Convert normalized slot to framebuffer pixel rect.
        const px: f32 = @as(f32, @floatCast(slot.x)) * @as(f32, @floatFromInt(content.w)) + @as(f32, @floatFromInt(content.x));
        const py: f32 = @as(f32, @floatCast(slot.y)) * @as(f32, @floatFromInt(content.h)) + @as(f32, @floatFromInt(content.y));
        const pw: f32 = @as(f32, @floatCast(slot.width)) * @as(f32, @floatFromInt(content.w));

        // Top-right corner in GL coords (Y=0 at bottom). py is top-down from the
        // framebuffer top, so the pane spans GL-Y [content.window_height - py - ph,
        // content.window_height - py]; its visual top edge is the higher value
        // (content.window_height - py). fillQuad's y is the quad's bottom edge (it extends
        // upward by dot_size), so inset the dot below the top edge by the margin.
        const gl_pane_top = content.window_height - py;
        const dot_x = px + pw - dot_size - dot_margin;
        const dot_y = gl_pane_top - dot_size - dot_margin;

        const color = titlebar.agentBadgeColor(det.state);
        ui_pipeline.fillQuad(dot_x, dot_y, dot_size, dot_size, color);
    }
}
