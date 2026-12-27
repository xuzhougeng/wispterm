const std = @import("std");
const tab = @import("tab.zig");
const undo = @import("undo_close.zig");
const Tree = @import("../split_tree.zig");
const CursorStyle = @import("../config.zig").CursorStyle;

fn placement(tree: *const Tree, pane: Tree.Node.Handle) ?undo.Split {
    var parent = tree.parentOf(pane) orelse return null;
    const split = tree.nodes[parent.idx()].split;
    var path: u32 = 1;
    while (parent != .root) {
        const ancestor = tree.parentOf(parent) orelse return null;
        if (path > std.math.maxInt(u32) >> 1) return null;
        path = (path << 1) | @as(u32, @intFromBool(tree.nodes[ancestor.idx()].split.right == parent));
        parent = ancestor;
    }
    return .{
        .horizontal = split.layout == .horizontal,
        .before = split.left == pane,
        .ratio = split.ratio,
        .path = path,
        .remaining_nodes = tree.nodes.len - 2,
        .zoomed = tree.zoomed == pane,
    };
}

fn anchor(tree: *const Tree, split: undo.Split) ?Tree.Node.Handle {
    if (tree.nodes.len != split.remaining_nodes) return null;
    var handle: Tree.Node.Handle = .root;
    var path = split.path;
    while (path > 1) : (path >>= 1) {
        const node = tree.nodes[handle.idx()];
        if (node != .split) return null;
        handle = if (path & 1 != 0) node.split.right else node.split.left;
    }
    return handle;
}

/// Snapshot one pane of the tab, or with a null `pane` the whole tab.
pub fn capture(history: *undo.History, allocator: std.mem.Allocator, index: usize, pane: ?Tree.Node.Handle) ?undo.Entry {
    if (index >= tab.g_tab_count) return null;
    const current = tab.g_tabs[index] orelse return null;
    if (current.tmux_window_id != null) return null;
    if (current.kind == .ai_chat) {
        const session = current.ai_chat_session orelse return null;
        if (!session.shouldPersistCopilot()) return null;
    }
    const partial = if (current.kind == .terminal and current.tree.isSplit()) pane else null;
    if (partial == null and tab.g_tab_count <= 1) return null;
    var arena = std.heap.ArenaAllocator.init(allocator);
    var keep = false;
    defer if (!keep) arena.deinit();
    const alloc = arena.allocator();
    if (current.undo_id == 0) {
        current.undo_id = history.next_id;
        history.next_id += 1;
    }
    var entry = undo.Entry{ .arena = undefined, .owner = current.undo_id, .index = index, .snapshot = undefined };
    if (partial) |handle| {
        entry.split = placement(&current.tree, handle) orelse return null;
        const surface = switch (current.tree.nodes[handle.idx()]) {
            .leaf => |leaf| leaf.surface(),
            .split => return null,
        };
        entry.snapshot = .{
            .title_override = tab.snapshotTitleOverride(alloc, surface) catch return null,
            .tree = tab.snapshotNode(alloc, &current.tree, handle) catch return null,
        };
    } else {
        entry.snapshot = tab.snapshotTab(alloc, current) catch return null;
    }
    entry.arena = arena;
    keep = true;
    return entry;
}

pub const Result = union(enum) { failed, split: usize, tab: usize, existing };

pub fn restore(entry: *const undo.Entry, allocator: std.mem.Allocator, cols: u16, rows: u16, style: CursorStyle, blink: bool) Result {
    const snap = &entry.snapshot;
    if (entry.split) |split| {
        for (tab.g_tabs[0..tab.g_tab_count], 0..) |maybe_tab, index| {
            const current = maybe_tab orelse continue;
            if (current.undo_id != entry.owner or current.kind != .terminal) continue;
            const at = anchor(&current.tree, split) orelse break;
            var leaf = tab.restoreTree(allocator, snap, cols, rows, style, blink) catch return .failed;
            defer leaf.deinit();
            const direction: Tree.Split.Direction = if (split.horizontal)
                (if (split.before) .left else .right)
            else
                (if (split.before) .up else .down);
            const joined = current.tree.split(allocator, at, direction, split.ratio, &leaf) catch return .failed;
            const parent = joined.nodes[at.idx()].split;
            current.tree.deinit();
            current.tree = joined;
            current.focused = if (split.before) parent.left else parent.right;
            if (split.zoomed) current.tree.zoom(current.focused);
            if (snap.title_override) |title| {
                if (current.focusedSurface()) |surface| surface.setTitleOverride(title);
            }
            return .{ .split = index };
        }
    }
    const before = tab.g_tab_count;
    if (!tab.restoreTab(allocator, snap, cols, rows, style, blink)) return .failed;
    if (tab.g_tab_count == before) return .existing;
    if (entry.split == null) tab.g_tabs[before].?.undo_id = entry.owner;
    return .{ .tab = @min(entry.index, before) };
}

test "undo tab restores focused and zoomed leaves, retains the entry when at the tab limit" {
    const active = @import("active_tab.zig");
    const allocator = std.testing.allocator;
    const saved_index = active.g_active_tab;
    const saved_count = tab.g_tab_count;
    const saved_first = tab.g_tabs[0];
    defer {
        active.g_active_tab = saved_index;
        tab.g_tab_count = saved_count;
        tab.g_tabs[0] = saved_first;
    }
    var history: undo.History = .{};
    defer history.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    const leaf = try arena.allocator().create(@import("../session_persist.zig").NodeSnap);
    leaf.* = .{ .leaf = .{ .kind = .preview } };
    history.push(.{
        .arena = arena,
        .snapshot = .{
            .tree = .{ .split = .{ .layout = .horizontal, .ratio = 0.4, .left = leaf, .right = leaf } },
            .focused_leaf = 1,
            .zoomed_leaf = 1,
        },
        .owner = 22,
        .index = 0,
    });
    tab.g_tab_count = tab.MAX_TABS;
    try std.testing.expect(restore(history.peek().?, allocator, 80, 24, .block, false) == .failed);
    tab.g_tab_count = 0;
    const result = restore(history.peek().?, allocator, 80, 24, .block, false);
    try std.testing.expectEqual(0, result.tab);
    const current = tab.g_tabs[0].?;
    defer {
        current.deinit(allocator);
        allocator.destroy(current);
    }
    history.pop();
    try std.testing.expectEqual(22, current.undo_id);
    try std.testing.expectEqual(current.tree.nodes[0].split.right, current.focused);
    try std.testing.expectEqual(current.focused, current.tree.zoomed.?);
}

test "undo close restores just the closed split and preserves the surviving terminal" {
    const active = @import("active_tab.zig");
    const allocator = std.testing.allocator;
    const saved_index = active.g_active_tab;
    const saved_count = tab.g_tab_count;
    const saved_first = tab.g_tabs[0];
    defer {
        active.g_active_tab = saved_index;
        tab.g_tab_count = saved_count;
        tab.g_tabs[0] = saved_first;
    }
    var surface: @import("../Surface.zig") = undefined;
    surface.ref_count = 1;
    surface.ssh_connection = null;
    surface.title_override_len = 0;
    surface.cwd_path_len = 0;
    surface.initial_cwd_path_len = 0;
    var current = tab.TabState{ .tree = try Tree.init(allocator, &surface) };
    defer current.deinit(allocator);
    tab.g_tabs[0] = &current;
    tab.g_tab_count = 1;
    active.g_active_tab = 0;
    var history: undo.History = .{};
    defer history.deinit();
    try std.testing.expect(capture(&history, allocator, 0, current.focused) == null);
    _ = tab.splitIntoPreview(allocator) orelse return error.SplitFailed;
    current.focused = tab.previewForReuse(allocator, &current, .markdown) orelse return error.PreviewMissing;
    current.tree.zoom(current.focused);
    current.tmux_window_id = 2;
    try std.testing.expect(capture(&history, allocator, 0, current.focused) == null);
    current.tmux_window_id = null;
    history.push(capture(&history, allocator, 0, current.focused).?);
    try std.testing.expectEqual(tab.CloseResult.closed_split, tab.closeFocusedSplit(allocator));
    try std.testing.expect(current.focusedSurface() == &surface);
    const result = restore(history.peek().?, allocator, 80, 24, .block, false);
    try std.testing.expectEqual(0, result.split);
    history.pop();
    try std.testing.expectEqual(1, tab.g_tab_count);
    try std.testing.expectEqual(3, current.tree.nodes.len);
    try std.testing.expectEqual(current.focused, current.tree.zoomed.?);
    try std.testing.expect(current.tree.nodes[current.focused.idx()].leaf == .preview);
    var iterator = current.tree.surfaces();
    try std.testing.expect(iterator.next().?.surface == &surface);
    try std.testing.expect(iterator.next() == null);
}

test "undo split remembers a nested right branch across handle repacking" {
    var nodes = [_]Tree.Node{
        .{ .split = .{ .layout = .horizontal, .ratio = 0.5, .left = @fromBackingInt(1), .right = @fromBackingInt(2) } },
        .{ .leaf = undefined },
        .{ .split = .{ .layout = .vertical, .ratio = 0.25, .left = @fromBackingInt(3), .right = @fromBackingInt(4) } },
        .{ .leaf = undefined },
        .{ .leaf = undefined },
    };
    var tree = Tree{ .arena = undefined, .nodes = &nodes, .zoomed = @fromBackingInt(3) };
    const split = placement(&tree, @fromBackingInt(3)).?;
    try std.testing.expect(!split.horizontal and split.before and split.zoomed);
    try std.testing.expectEqual(@as(f16, 0.25), split.ratio);
    try std.testing.expectEqual(null, anchor(&tree, split));
    tree.nodes = nodes[0..3];
    nodes[0].split.right = @fromBackingInt(1);
    nodes[0].split.left = @fromBackingInt(2);
    nodes[2] = .{ .leaf = undefined };
    try std.testing.expectEqual(1, anchor(&tree, split).?.idx());
}
