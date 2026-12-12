const std = @import("std");
const protocol = @import("protocol.zig");
const Allocator = std.mem.Allocator;

pub fn parse(arena: Allocator, provider: protocol.Provider, surface: []const u8, launch: []const u8, input: []const u8) !protocol.Request {
    if (!protocol.validHexId(surface, 16) or !protocol.validHexId(launch, 32)) return error.InvalidPane;
    const payload = try std.json.parseFromSliceLeaky(struct {
        hook_event_name: enum { SessionStart, SessionEnd },
        session_id: []const u8,
        cwd: ?[]const u8 = null,
        agent_id: ?[]const u8 = null,
        parent_session_id: ?[]const u8 = null,
    }, arena, input, .{ .ignore_unknown_fields = true });
    if (payload.agent_id != null or payload.parent_session_id != null) return error.Subagent;
    const kind = @tagName(provider);
    _ = protocol.Session.parse(kind, payload.session_id) orelse return error.InvalidSession;
    return .{
        .cmd = if (payload.hook_event_name == .SessionStart) .session_start else .session_end,
        .kind = kind,
        .id = surface,
        .launch_id = launch,
        .session_id = payload.session_id,
        .cwd = if (payload.hook_event_name == .SessionStart) payload.cwd orelse "" else "",
    };
}

pub fn context(arena: Allocator, surface: []const u8) ![]const u8 {
    const message = try arena.print("Your WispTerm pane is {s} (WISPTERM_SURFACE_ID). For user-requested terminal coordination use the wispterm skill and wisptermctl panes. Never send input to your own pane or approve another agent's requests.", .{surface});
    return std.json.Stringify.valueAlloc(arena, .{
        .hookSpecificOutput = .{ .hookEventName = "SessionStart", .additionalContext = message },
    }, .{});
}

test "hook validates pane, event and session, ignores subagents and does not echo private payloads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const surface = "0000000000000012";
    const launch = "0123456789abcdef0123456789abcdef";
    const input =
        \\{"hook_event_name":"SessionStart","session_id":"abc-123","cwd":"secret","transcript_path":null}
    ;
    const request = try parse(alloc, .codex, surface, launch, input);
    try std.testing.expectEqual(.session_start, request.cmd);
    try std.testing.expectEqualStrings("abc-123", request.session_id);
    try std.testing.expectEqualStrings("secret", request.cwd);
    const output = try context(alloc, request.id);
    try std.testing.expect(std.mem.indexOf(u8, output, surface) != null);
    for ([_][]const u8{ launch, "abc-123", "secret" }) |private| {
        try std.testing.expect(std.mem.indexOf(u8, output, private) == null);
    }
    try std.testing.expectError(error.InvalidPane, parse(alloc, .codex, "label", launch, input));
    try std.testing.expectError(error.InvalidSession, parse(alloc, .claude_code, surface, launch,
        \\{"session_id":"--wrong;id","hook_event_name":"SessionStart"}
    ));
    try std.testing.expectError(error.Subagent, parse(alloc, .claude_code, surface, launch,
        \\{"session_id":"abc","agent_id":"sub","hook_event_name":"SessionStart"}
    ));
}
