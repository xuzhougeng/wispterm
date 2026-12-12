const std = @import("std");
const sessions = @import("../command/agent_sessions.zig");
const tab = @import("tab.zig");
const activity = @import("../ctl/activity.zig");
const Surface = @import("../Surface.zig");

fn collectPane(list: *sessions.List, filter: []const u8, surface: *Surface, index: usize, pane: usize) void {
    const job = activity.shared.lookup(&surface.remote_id, false);
    var detection = surface.agentDetectionShared();
    if (!detection.app.isTerminalAgent()) {
        const live = job orelse return;
        const binding = live.session orelse return;
        if (live.state != .running or live.ambiguous) return;
        detection.app = switch (binding.provider) {
            .claude_code => .claude_code,
            .codex => .codex,
        };
    }
    const target = sessions.Target.init(.pane, &surface.remote_id) orelse return;
    var message: [384]u8 = undefined;
    surface.render_state.mutex.lock();
    defer surface.render_state.mutex.unlock();
    const label = if (job) |*live| live.label.slice() else "";
    const title = if (label.len > 0) label else surface.getTitle();
    list.add(filter, target, detection, index, pane, title, surface.program_statuses.primaryMessage(&message));
}

pub fn collect(list: *sessions.List, filter: []const u8) void {
    for (tab.g_tabs[0..tab.g_tab_count], 0..) |maybe_tab, index| {
        const current = maybe_tab orelse continue;
        if (current.kind == .terminal) {
            var iterator = current.tree.surfaces();
            var pane: usize = 0;
            while (iterator.next()) |entry| : (pane += 1) collectPane(list, filter, entry.surface, index, pane);
        }
        const session = switch (current.kind) {
            .ai_chat => current.ai_chat_session,
            .terminal => current.copilot_session,
            else => null,
        } orelse continue;
        const kind: @FieldType(sessions.Target, "kind") = if (current.kind == .ai_chat) .chat else .copilot;
        const target = sessions.Target.init(kind, session.sessionId()) orelse continue;
        list.add(filter, target, .{ .app = .assistant, .state = tab.sessionAgentState(session) }, index, 0, session.title(), "");
    }
}

test "OSC status supplies a live pane and message, excluding ordinary programs" {
    var surface: Surface = undefined;
    surface.remote_id = "agent-session-01".*;
    surface.program_statuses = .{};
    defer surface.program_statuses.deinit(std.testing.allocator);
    surface.render_state = .{ .terminal = &surface.terminal };
    surface.title_override_len = 0;
    surface.setTitleOverride("frontend");
    var list: sessions.List = .{};
    defer list.deinit();
    try surface.program_statuses.apply(std.testing.allocator, .{ .state = .working, .data = "app=make" });
    collectPane(&list, "", &surface, 1, 2);
    try std.testing.expectEqual(0, list.len);
    try surface.program_statuses.apply(std.testing.allocator, .{ .state = .working, .data = "app=codex" });
    try surface.program_statuses.apply(std.testing.allocator, .{ .state = .blocked, .data = "id=build:kind=permission:msg=QWNjZXB0Pw==" });
    collectPane(&list, "accept", &surface, 1, 2);
    try std.testing.expectEqual(1, list.len);
    const row = list.item(1).?.session.row;
    try std.testing.expectEqualStrings(&surface.remote_id, row.target.id());
    try std.testing.expectEqual(.waiting_approval, row.state);
    try std.testing.expect(std.mem.indexOf(u8, row.label(), "frontend") != null);
    try std.testing.expect(std.mem.endsWith(u8, row.label(), "Accept?"));
}
