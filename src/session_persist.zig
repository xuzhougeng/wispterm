// src/session_persist.zig
const app_io = @import("runtime.zig");
const std = @import("std");
const builtin = @import("builtin");
const platform_atomic_file = @import("platform/atomic_file.zig");
const program_resume = @import("terminal_agents/program_resume.zig");

const log = std.log.scoped(.session_persist);

// On-disk JSON uses std.json's default tagged-union encoding:
// nodes appear as {"leaf": {...}} or {"split": {...}}, not {"kind": ..., ...}.
// Surface kinds appear as {"local_shell": {...}} or {"ssh": {...}}.
// The spec illustrates the conceptual schema; this is the literal wire format.

pub const SCHEMA_VERSION: u32 = 2; // was 1: added LeafSnap.kind + preview

pub const Layout = enum { horizontal, vertical };

pub const PiLaunchKind = enum { local, wsl, ssh };

/// Build the shell-neutral local/WSL restore command. The path is quoted with
/// double quotes, which works in PowerShell and POSIX shells for ordinary
/// session paths; interpolation/quote characters are rejected conservatively.
pub fn formatPiSessionResumeCommand(buf: []u8, path: []const u8) ?[]const u8 {
    if (path.len == 0 or std.mem.indexOfAny(u8, path, "\"`$\r\n") != null) return null;
    return std.mem.print(buf, "pi --session \"{s}\"\r", .{path}) catch null;
}

pub fn shouldRestorePiSession(path: []const u8, launch_kind: PiLaunchKind) bool {
    switch (launch_kind) {
        .wsl, .ssh => return path.len > 0,
        .local => {},
    }
    if (path.len == 0) return false;
    // On Windows a local tab whose saved path starts with '/' recorded a WSL
    // or SSH guest path; it is not a host path. On POSIX every absolute path
    // starts with '/', so the existence check below is the only stale test.
    if (builtin.os.tag == .windows and path[0] == '/') return false;
    if (!std.fs.path.isAbsolute(path)) return false;
    std.Io.Dir.accessAbsolute(app_io.io(), path, .{}) catch return false;
    return true;
}

test "shouldRestorePiSession restores an existing local POSIX session file" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(app_io.io(), .{ .sub_path = "session.jsonl", .data = "{}\n" });
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = buf[0..try tmp.dir.realPathFile(app_io.io(), "session.jsonl", &buf)];
    try std.testing.expect(shouldRestorePiSession(path, .local));
    try std.testing.expect(!shouldRestorePiSession("relative/session.jsonl", .local));
}

test "shouldRestorePiSession rejects stale host paths and allows remote paths" {
    try std.testing.expect(!shouldRestorePiSession("/home/pi/.pi/session.jsonl", .local));
    try std.testing.expect(!shouldRestorePiSession("", .wsl));
    try std.testing.expect(shouldRestorePiSession("/home/pi/.pi/session.jsonl", .wsl));
    try std.testing.expect(shouldRestorePiSession("/home/pi/.pi/session.jsonl", .ssh));
}

test "formatPiSessionResumeCommand preserves spaces and unicode" {
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "pi --session \"C:\\Users\\Inter User\\会话.jsonl\"\r",
        formatPiSessionResumeCommand(&buf, "C:\\Users\\Inter User\\会话.jsonl").?,
    );
    try std.testing.expect(formatPiSessionResumeCommand(&buf, "C:\\bad\\$session.jsonl") == null);
    try std.testing.expect(formatPiSessionResumeCommand(&buf, "C:\\bad\\\"session.jsonl") == null);
}

pub const SurfaceSnap = union(enum) {
    local_shell: LocalShellSnap,
    ssh: SshSnap,

    pub const RerunSnap = struct {
        /// As passed to the PTY launcher, for this operating system.
        command_line: []const u8,
        label: []const u8 = "",
    };

    pub const LocalShellSnap = struct {
        cwd: ?[]const u8 = null,
        command: ?[]const []const u8 = null,
        /// Set for a pane opened with `wisptermctl run --persist`: start this
        /// command instead of a shell. Only startup snapshots carry it, and
        /// only they may run it; see `prepareReruns` and `dropReruns`.
        rerun: ?RerunSnap = null,
        /// Only startup snapshots can carry a live local agent binding.
        program: ?program_resume.Program = null,
        /// Absolute Pi JSONL session path reported by the companion.
        /// Absent in older snapshots and for ordinary shells.
        pi_session_path: ?[]const u8 = null,
        pi_launch_kind: PiLaunchKind = .local,
    };

    pub const SshSnap = struct {
        cwd: ?[]const u8 = null,
        user: []const u8,
        host: []const u8,
        port: u16 = 22,
        // OpenSSH ProxyJump spec ([user@]host[:port], comma-separated for
        // multi-hop). Defaulted so older session files without it still load.
        // Not a secret, so persisting it does not violate invariant I1.
        proxy_jump: []const u8 = "",
        network_proxy_type: []const u8 = "",
        network_proxy_host: []const u8 = "",
        network_proxy_port: []const u8 = "",
        /// Remote Pi JSONL session path for direct SSH restore.
        pi_session_path: ?[]const u8 = null,
        // SECURITY INVARIANT (I1): NO password field. Adding one would
        // cause SSH passwords to be persisted to disk on every close.
    };
};

pub const PreviewSnap = struct {
    kind: @import("preview/markdown.zig").Kind = .markdown,
    path: []const u8 = "",
    // Where `path` lives. A WSL/SSH preview reloaded as local can never open
    // (`/home/...` is not a Windows path). Absent in older files → local.
    source: Source = .local,

    pub const Source = union(enum) {
        local,
        wsl,
        ssh: SurfaceSnap.SshSnap, // endpoint only; no password (invariant I1)
    };
};

pub const NodeSnap = union(enum) {
    leaf: LeafSnap,
    split: SplitSnap,

    pub const LeafSnap = struct {
        kind: Kind = .terminal,
        surface: SurfaceSnap = .{ .local_shell = .{} }, // valid only when kind == .terminal
        preview: ?PreviewSnap = null, //                   present when kind == .preview
        pub const Kind = enum { terminal, preview };
    };

    pub const SplitSnap = struct {
        layout: Layout,
        ratio: f64,
        left: *NodeSnap,
        right: *NodeSnap,
    };
};

pub const AiHistorySnap = struct {
    source_id: []const u8,
    target_kind: []const u8,
    target_name: []const u8 = "",
};

pub const TabSnap = struct {
    title_override: ?[]const u8 = null,
    focused_leaf: u32 = 0,
    zoomed_leaf: ?u32 = null,
    tree: NodeSnap,
    // When non-null this tab is an AI Chat tab: it is restored by reopening the
    // agent history session of this id (the conversation lives in the persisted
    // agent history store, not in this snapshot), and `tree` is an ignored
    // placeholder. Absent in older snapshots → null → ordinary terminal tab.
    ai_session_id: ?[]const u8 = null,
    ai_history: ?AiHistorySnap = null,
    // Active Copilot sidebar conversation for a `.terminal` tab. The conversation
    // lives in the agent-history store; this only points at it (mirrors
    // `ai_session_id`). Null in older snapshots → no Copilot conversation.
    copilot_session_id: ?[]const u8 = null,
    // Whether the Copilot sidebar was open when snapshotted. False in older
    // snapshots → sidebar starts collapsed (conversation still loaded).
    copilot_visible: bool = false,
};

pub const Session = struct {
    version: u32 = SCHEMA_VERSION,
    active_tab: u32 = 0,
    tabs: []TabSnap,
    /// SSH profile names of active tmux control-mode sessions (Phase 3d #4c).
    /// tmux is per-connection (one controller → N window-tabs), so these are
    /// persisted once per connection (not as per-tab surface trees); on restore
    /// each re-attaches via the profile (which re-supplies the password). Older
    /// session files omit this; it defaults to empty.
    tmux_profiles: []const []const u8 = &.{},
};

pub fn dumpSessionToString(allocator: std.mem.Allocator, session: Session) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, session, .{});
}

pub fn loadSessionFromString(
    allocator: std.mem.Allocator,
    bytes: []const u8,
) !std.json.Parsed(Session) {
    return std.json.parseFromSlice(Session, allocator, bytes, .{
        .ignore_unknown_fields = true,
        // Copy ALL strings into the Parsed arena. The default (alloc_if_needed)
        // slices escape-free strings straight from `bytes`, which loadSession
        // frees right after — leaving every such string (tab titles, ssh fields,
        // tmux profile names) dangling once the buffer is reused.
        .allocate = .alloc_always,
    });
}

pub const RATIO_MIN: f64 = 0.05;
pub const RATIO_MAX: f64 = 0.95;

/// Clamp ratios into a usable range and clamp out-of-range indices to safe
/// defaults. Apply once after JSON parsing, before handing the Session to
/// the rebuild path. Idempotent.
pub fn normalize(session: *Session) void {
    if (session.tabs.len == 0) return;
    if (session.active_tab >= session.tabs.len) {
        session.active_tab = 0;
    }
    for (session.tabs) |*tab| {
        const leaf_count = countLeaves(&tab.tree);
        if (leaf_count == 0) continue;
        if (tab.focused_leaf >= leaf_count) tab.focused_leaf = 0;
        if (tab.zoomed_leaf) |zl| {
            if (zl >= leaf_count) tab.zoomed_leaf = null;
        }
        clampRatios(&tab.tree);
    }
}

const ProgramIndex = std.AutoHashMapUnmanaged(program_resume.Program.Key, *SurfaceSnap.LocalShellSnap);

/// Check the entire snapshot before opening any PTY so a duplicate in a
/// later tab can also disqualify the first occurrence.
pub fn prepareStartupPrograms(allocator: std.mem.Allocator, session: *Session) void {
    var seen: ProgramIndex = .empty;
    defer seen.deinit(allocator);
    for (session.tabs) |*tab| prepareNode(allocator, &seen, &tab.tree);
}

fn prepareNode(allocator: std.mem.Allocator, seen: *ProgramIndex, node: *NodeSnap) void {
    switch (node.*) {
        .split => |split| {
            prepareNode(allocator, seen, split.left);
            prepareNode(allocator, seen, split.right);
        },
        .leaf => |*leaf| {
            if (leaf.kind != .terminal or leaf.surface != .local_shell) return;
            const shell = &leaf.surface.local_shell;
            const program = shell.program orelse return;
            shell.program = null;
            if (shell.pi_launch_kind != .local or shell.pi_session_path != null or shell.command != null or shell.rerun != null) return;
            const cwd = shell.cwd orelse return;
            if (!program_resume.validCwd(cwd) or !directoryExists(cwd)) {
                shell.cwd = null;
                return;
            }
            const key = program.key() orelse return;
            const entry = seen.getOrPut(allocator, key) catch return;
            if (entry.found_existing) {
                entry.value_ptr.*.program = null;
                return;
            }
            entry.value_ptr.* = shell;
            shell.program = program;
        },
    }
}

/// Forget every command to start again. A snapshot that did not come from this
/// instance's own shutdown (a recipe someone shared) must not run anything.
pub fn dropReruns(session: *Session) void {
    for (session.tabs) |*tab| eachRerun(&tab.tree, .drop);
}

/// Keep only the commands that can start where they were first started. A
/// command never runs in some other directory: its pane becomes a plain shell.
pub fn prepareReruns(session: *Session) void {
    for (session.tabs) |*tab| eachRerun(&tab.tree, .check);
}

fn eachRerun(node: *NodeSnap, action: enum { drop, check }) void {
    switch (node.*) {
        .split => |split| {
            eachRerun(split.left, action);
            eachRerun(split.right, action);
        },
        .leaf => |*leaf| {
            if (leaf.surface != .local_shell) return;
            const shell = &leaf.surface.local_shell;
            const rerun = shell.rerun orelse return;
            if (action == .drop or rerun.command_line.len == 0 or std.mem.indexOfScalar(u8, rerun.command_line, 0) != null) {
                shell.rerun = null;
                return;
            }
            // Null: the command was started in the default directory.
            const cwd = shell.cwd orelse return;
            if (program_resume.validCwd(cwd) and directoryExists(cwd)) return;
            shell.rerun = null;
            shell.cwd = null;
        },
    }
}

fn hasRerun(node: *const NodeSnap) bool {
    return switch (node.*) {
        .split => |split| hasRerun(split.left) or hasRerun(split.right),
        .leaf => |leaf| leaf.surface == .local_shell and leaf.surface.local_shell.rerun != null,
    };
}

test "commands to start again: checked for a restart, never kept for a recipe" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(app_io.io(), ".", allocator);
    defer allocator.free(dir);
    const gone = try std.fs.path.join(allocator, &.{ dir, "gone" });
    defer allocator.free(gone);

    const rerun: SurfaceSnap.RerunSnap = .{ .command_line = "make \"a b\"", .label = "build" };
    var here = NodeSnap{ .leaf = .{ .surface = .{ .local_shell = .{ .cwd = dir, .rerun = rerun } } } };
    var missing = NodeSnap{ .leaf = .{ .surface = .{ .local_shell = .{ .cwd = gone, .rerun = rerun } } } };
    var tabs = [_]TabSnap{
        .{ .tree = .{ .split = .{ .layout = .horizontal, .ratio = 0.5, .left = &here, .right = &missing } } },
        .{ .tree = .{ .leaf = .{ .surface = .{ .local_shell = .{ .rerun = rerun } } } } },
        .{ .tree = .{ .leaf = .{ .surface = .{ .local_shell = .{ .rerun = .{ .command_line = "" } } } } } },
    };
    const json = try dumpSessionToString(allocator, .{ .tabs = &tabs });
    defer allocator.free(json);
    var loaded = try loadSessionFromString(allocator, json);
    defer loaded.deinit();
    const saved = loaded.value.tabs;

    prepareReruns(&loaded.value);
    const left = saved[0].tree.split.left.leaf.surface.local_shell;
    try std.testing.expectEqualStrings("make \"a b\"", left.rerun.?.command_line);
    try std.testing.expectEqualStrings("build", left.rerun.?.label);
    const right = saved[0].tree.split.right.leaf.surface.local_shell;
    try std.testing.expect(right.rerun == null and right.cwd == null);
    try std.testing.expect(saved[1].tree.leaf.surface.local_shell.rerun != null);
    try std.testing.expect(saved[2].tree.leaf.surface.local_shell.rerun == null);

    dropReruns(&loaded.value);
    for (saved) |*tab| try std.testing.expect(!hasRerun(&tab.tree));
}

test "a session file with commands in it is readable by its owner only" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(app_io.io(), ".", allocator);
    defer allocator.free(dir);
    const path = try std.fs.path.join(allocator, &.{ dir, "session.json" });
    defer allocator.free(path);
    var tabs = [_]TabSnap{.{ .tree = .{ .leaf = .{ .surface = .{ .local_shell = .{ .rerun = .{ .command_line = "make" } } } } } }};
    try dumpSession(allocator, path, .{ .tabs = &tabs });
    const stat = try tmp.dir.statFile(app_io.io(), "session.json", .{});
    try std.testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
}

fn directoryExists(path: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(app_io.io(), path, .{}) catch return false;
    dir.close(app_io.io());
    return true;
}

fn clampRatios(node: *NodeSnap) void {
    switch (node.*) {
        .leaf => {},
        .split => |*sp| {
            if (sp.ratio < RATIO_MIN) sp.ratio = RATIO_MIN;
            if (sp.ratio > RATIO_MAX) sp.ratio = RATIO_MAX;
            if (std.math.isNan(sp.ratio)) sp.ratio = 0.5;
            clampRatios(sp.left);
            clampRatios(sp.right);
        },
    }
}

pub fn countLeaves(node: *const NodeSnap) u32 {
    return switch (node.*) {
        .leaf => 1,
        .split => |sp| countLeaves(sp.left) + countLeaves(sp.right),
    };
}

test "session_persist: empty Session compiles and has expected defaults" {
    const empty: Session = .{ .tabs = &.{} };
    try std.testing.expectEqual(@as(u32, SCHEMA_VERSION), empty.version);
    try std.testing.expectEqual(@as(u32, 0), empty.active_tab);
    try std.testing.expectEqual(@as(usize, 0), empty.tabs.len);
}

test "startup programs survive a round trip and reject duplicates across splits and tabs" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = buf[0..try tmp.dir.realPath(app_io.io(), &buf)];
    const id = "019abcde-1234-7456-a890-123456789abc";
    const shell: SurfaceSnap.LocalShellSnap = .{
        .cwd = cwd,
        .program = .{ .agent = "codex", .session_id = id },
    };
    var left: NodeSnap = .{ .leaf = .{ .surface = .{ .local_shell = shell } } };
    var right = left;
    right.leaf.surface.local_shell.program.?.agent = "claude_code";
    var tabs = [_]TabSnap{
        .{ .tree = .{ .split = .{ .layout = .horizontal, .ratio = 0.5, .left = &left, .right = &right } }, .focused_leaf = 1 },
        .{ .tree = left },
        .{ .tree = right },
    };
    tabs[1].tree.leaf.surface.local_shell.program.?.session_id = "019ABCDE-1234-7456-A890-123456789ABC";
    tabs[2].tree.leaf.surface.local_shell.cwd = try std.mem.concat(allocator, u8, &.{ cwd, "/missing" });
    defer allocator.free(tabs[2].tree.leaf.surface.local_shell.cwd.?);
    const bytes = try dumpSessionToString(allocator, .{ .tabs = &tabs });
    defer allocator.free(bytes);
    var parsed = try loadSessionFromString(allocator, bytes);
    defer parsed.deinit();
    prepareStartupPrograms(allocator, &parsed.value);
    const result = parsed.value.tabs;
    try std.testing.expectEqual(1, result[0].focused_leaf);
    try std.testing.expect(result[0].tree.split.left.leaf.surface.local_shell.program == null);
    try std.testing.expect(result[1].tree.leaf.surface.local_shell.program == null);
    const claude = result[0].tree.split.right.leaf.surface.local_shell.program.?;
    try std.testing.expectEqualStrings("claude_code", claude.agent);
    try std.testing.expectEqualStrings(id, claude.session_id);
    try std.testing.expect(result[2].tree.leaf.surface.local_shell.program == null);
    try std.testing.expect(result[2].tree.leaf.surface.local_shell.cwd == null);
}

test "legacy and malformed optional program metadata keep the ordinary terminal" {
    const allocator = std.testing.allocator;
    var loaded = try loadSessionFromString(allocator,
        \\{"version":2,"tabs":[
        \\ {"tree":{"leaf":{"surface":{"local_shell":{}}}}},
        \\ {"tree":{"leaf":{"surface":{"local_shell":{"program":"codex --last"}}}}},
        \\ {"tree":{"leaf":{"surface":{"local_shell":{"program":{"agent":"codex","session_id":7}}}}}}
        \\]}
    );
    defer loaded.deinit();
    prepareStartupPrograms(allocator, &loaded.value);
    try std.testing.expectEqual(3, loaded.value.tabs.len);
    for (loaded.value.tabs) |tab| try std.testing.expect(tab.tree.leaf.surface.local_shell.program == null);
}

test "session_persist: round-trip simple local-shell session via JSON" {
    const allocator = std.testing.allocator;

    const leaf_node = NodeSnap{ .leaf = .{ .surface = .{ .local_shell = .{
        .cwd = "/home/user",
        .command = null,
        .pi_session_path = "/home/user/会话 with spaces/.pi/agent/sessions/demo.jsonl",
        .pi_launch_kind = .wsl,
    } } } };
    const tabs = [_]TabSnap{.{
        .title_override = null,
        .focused_leaf = 0,
        .zoomed_leaf = null,
        .tree = leaf_node,
    }};
    const original: Session = .{ .active_tab = 0, .tabs = @constCast(&tabs) };

    const json = try dumpSessionToString(allocator, original);
    defer allocator.free(json);

    var parsed = try loadSessionFromString(allocator, json);
    defer parsed.deinit();

    try std.testing.expectEqual(@as(u32, SCHEMA_VERSION), parsed.value.version);
    try std.testing.expectEqual(@as(u32, 0), parsed.value.active_tab);
    try std.testing.expectEqual(@as(usize, 1), parsed.value.tabs.len);
    const leaf = switch (parsed.value.tabs[0].tree) {
        .leaf => |l| l,
        .split => return error.UnexpectedSplit,
    };
    const sh = switch (leaf.surface) {
        .local_shell => |s| s,
        .ssh => return error.UnexpectedSsh,
    };
    try std.testing.expectEqualStrings("/home/user", sh.cwd.?);
    try std.testing.expect(sh.command == null);
    try std.testing.expectEqualStrings("/home/user/会话 with spaces/.pi/agent/sessions/demo.jsonl", sh.pi_session_path.?);
    try std.testing.expectEqual(PiLaunchKind.wsl, sh.pi_launch_kind);
}

test "session_persist: AI chat tab round-trips its ai_session_id" {
    const allocator = std.testing.allocator;

    const placeholder = NodeSnap{ .leaf = .{ .surface = .{ .local_shell = .{} } } };
    const tabs = [_]TabSnap{.{
        .tree = placeholder,
        .ai_session_id = "sess-abc-123",
    }};
    const original: Session = .{ .active_tab = 0, .tabs = @constCast(&tabs) };

    const json = try dumpSessionToString(allocator, original);
    defer allocator.free(json);

    var parsed = try loadSessionFromString(allocator, json);
    defer parsed.deinit();

    try std.testing.expectEqual(@as(usize, 1), parsed.value.tabs.len);
    try std.testing.expect(parsed.value.tabs[0].ai_session_id != null);
    try std.testing.expectEqualStrings("sess-abc-123", parsed.value.tabs[0].ai_session_id.?);
}

test "session_persist: AI history tab round-trips its source snapshot" {
    const allocator = std.testing.allocator;

    const placeholder = NodeSnap{ .leaf = .{ .surface = .{ .local_shell = .{} } } };
    const tabs = [_]TabSnap{.{
        .tree = placeholder,
        .ai_history = .{
            .source_id = "local-codex",
            .target_kind = "local",
            .target_name = "Local",
        },
    }};
    const original: Session = .{ .active_tab = 0, .tabs = @constCast(&tabs) };

    const json = try dumpSessionToString(allocator, original);
    defer allocator.free(json);

    var parsed = try loadSessionFromString(allocator, json);
    defer parsed.deinit();

    try std.testing.expectEqual(@as(usize, 1), parsed.value.tabs.len);
    try std.testing.expect(parsed.value.tabs[0].ai_history != null);
    const history = parsed.value.tabs[0].ai_history.?;
    try std.testing.expectEqualStrings("local-codex", history.source_id);
    try std.testing.expectEqualStrings("local", history.target_kind);
}

test "session_persist: tab without ai_session_id defaults to null (back-compat)" {
    const allocator = std.testing.allocator;

    // An older snapshot has no ai_session_id field; it must parse as a terminal
    // tab (ai_session_id == null), not error.
    const json =
        \\{ "version": 1, "active_tab": 0, "tabs": [
        \\  { "focused_leaf": 0, "tree": { "leaf": { "surface": { "local_shell": {} } } } }
        \\] }
    ;
    var parsed = try loadSessionFromString(allocator, json);
    defer parsed.deinit();

    try std.testing.expectEqual(@as(usize, 1), parsed.value.tabs.len);
    try std.testing.expect(parsed.value.tabs[0].ai_session_id == null);
}

test "session_persist: old tab without ai_history defaults to null" {
    const allocator = std.testing.allocator;

    const json =
        \\{"version":1,"active_tab":0,"tabs":[{"tree":{"leaf":{"surface":{"local_shell":{}}}}}]}
    ;
    var parsed = try loadSessionFromString(allocator, json);
    defer parsed.deinit();

    try std.testing.expectEqual(@as(usize, 1), parsed.value.tabs.len);
    try std.testing.expect(parsed.value.tabs[0].ai_history == null);
}

test "session_persist: preview leaf round-trips through JSON" {
    const gpa = std.testing.allocator;
    var tabs = [_]TabSnap{.{ .tree = .{ .leaf = .{
        .kind = .preview,
        .preview = .{ .kind = .markdown, .path = "README.md" },
    } } }};
    const session = Session{ .version = SCHEMA_VERSION, .active_tab = 0, .tabs = &tabs };
    const json = try dumpSessionToString(gpa, session);
    defer gpa.free(json);
    var parsed = try loadSessionFromString(gpa, json);
    defer parsed.deinit();
    const leaf = switch (parsed.value.tabs[0].tree) {
        .leaf => |l| l,
        .split => return error.UnexpectedSplit,
    };
    try std.testing.expectEqual(NodeSnap.LeafSnap.Kind.preview, leaf.kind);
    try std.testing.expect(leaf.preview != null);
    try std.testing.expectEqualStrings("README.md", leaf.preview.?.path);
    try std.testing.expectEqual(@import("preview/markdown.zig").Kind.markdown, leaf.preview.?.kind);
    try std.testing.expect(leaf.preview.?.source == .local);
}

test "session_persist: preview source (wsl/ssh) round-trips; old previews default to local" {
    const gpa = std.testing.allocator;
    var wsl_leaf = NodeSnap{ .leaf = .{
        .kind = .preview,
        .preview = .{ .kind = .image, .path = "/home/me/a.png", .source = .wsl },
    } };
    var ssh_leaf = NodeSnap{ .leaf = .{
        .kind = .preview,
        .preview = .{ .kind = .image, .path = "/data/b.png", .source = .{ .ssh = .{
            .user = "me",
            .host = "10.0.0.2",
            .port = 2222,
            .proxy_jump = "jump",
        } } },
    } };
    var tabs = [_]TabSnap{.{ .tree = .{ .split = .{ .layout = .horizontal, .ratio = 0.5, .left = &wsl_leaf, .right = &ssh_leaf } } }};
    const json = try dumpSessionToString(gpa, .{ .tabs = &tabs });
    defer gpa.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "password") == null);

    var parsed = try loadSessionFromString(gpa, json);
    defer parsed.deinit();
    const sp = parsed.value.tabs[0].tree.split;
    try std.testing.expect(sp.left.leaf.preview.?.source == .wsl);
    const ssh = sp.right.leaf.preview.?.source.ssh;
    try std.testing.expectEqualStrings("me", ssh.user);
    try std.testing.expectEqualStrings("10.0.0.2", ssh.host);
    try std.testing.expectEqual(@as(u16, 2222), ssh.port);
    try std.testing.expectEqualStrings("jump", ssh.proxy_jump);

    const old = "{\"tabs\":[{\"tree\":{\"leaf\":{\"kind\":\"preview\",\"preview\":{\"kind\":\"image\",\"path\":\"/x.png\"}}}}]}";
    var old_parsed = try loadSessionFromString(gpa, old);
    defer old_parsed.deinit();
    try std.testing.expect(old_parsed.value.tabs[0].tree.leaf.preview.?.source == .local);
}

test "session_persist: old terminal leaf JSON (no kind field) still parses as terminal" {
    const gpa = std.testing.allocator;
    const old = "{\"version\":1,\"active_tab\":0,\"tabs\":[{\"tree\":{\"leaf\":{\"surface\":{\"local_shell\":{}}}}}]}";
    var parsed = try loadSessionFromString(gpa, old);
    defer parsed.deinit();
    const leaf = switch (parsed.value.tabs[0].tree) {
        .leaf => |l| l,
        .split => return error.UnexpectedSplit,
    };
    try std.testing.expectEqual(NodeSnap.LeafSnap.Kind.terminal, leaf.kind);
    try std.testing.expect(leaf.preview == null);
}

test "session_persist: round-trip nested split with SSH leaf" {
    const allocator = std.testing.allocator;

    var ssh_leaf = NodeSnap{ .leaf = .{ .surface = .{ .ssh = .{
        .cwd = "/var/log",
        .user = "root",
        .host = "srvA.example.com",
        .port = 2222,
    } } } };
    var local_leaf = NodeSnap{ .leaf = .{ .surface = .{ .local_shell = .{
        .cwd = "C:\\Users\\xzg",
        .command = null,
    } } } };
    const split = NodeSnap{ .split = .{
        .layout = .horizontal,
        .ratio = 0.6,
        .left = &ssh_leaf,
        .right = &local_leaf,
    } };
    const tabs = [_]TabSnap{.{
        .title_override = "work",
        .focused_leaf = 1,
        .zoomed_leaf = null,
        .tree = split,
    }};
    const original: Session = .{ .active_tab = 0, .tabs = @constCast(&tabs) };

    const json = try dumpSessionToString(allocator, original);
    defer allocator.free(json);

    var parsed = try loadSessionFromString(allocator, json);
    defer parsed.deinit();

    const sp = switch (parsed.value.tabs[0].tree) {
        .split => |s| s,
        .leaf => return error.UnexpectedLeaf,
    };
    try std.testing.expectEqual(Layout.horizontal, sp.layout);
    try std.testing.expectApproxEqAbs(@as(f64, 0.6), sp.ratio, 0.0001);
    const ssh = switch (sp.left.*) {
        .leaf => |l| switch (l.surface) {
            .ssh => |s| s,
            .local_shell => return error.UnexpectedShell,
        },
        .split => return error.UnexpectedSplit,
    };
    try std.testing.expectEqualStrings("root", ssh.user);
    try std.testing.expectEqualStrings("srvA.example.com", ssh.host);
    try std.testing.expectEqual(@as(u16, 2222), ssh.port);
    try std.testing.expectEqualStrings("/var/log", ssh.cwd.?);
    try std.testing.expectEqualStrings("work", parsed.value.tabs[0].title_override.?);
    try std.testing.expectEqual(@as(u32, 1), parsed.value.tabs[0].focused_leaf);
}

test "session_persist: SSH leaf round-trips its proxy jump host" {
    const allocator = std.testing.allocator;

    const leaf = NodeSnap{ .leaf = .{ .surface = .{ .ssh = .{
        .user = "root",
        .host = "internal.box",
        .port = 22,
        .proxy_jump = "admin@bastion.example.com:2200",
    } } } };
    const tabs = [_]TabSnap{.{ .focused_leaf = 0, .tree = leaf }};
    const original: Session = .{ .active_tab = 0, .tabs = @constCast(&tabs) };

    const json = try dumpSessionToString(allocator, original);
    defer allocator.free(json);

    var parsed = try loadSessionFromString(allocator, json);
    defer parsed.deinit();

    const ssh = switch (parsed.value.tabs[0].tree) {
        .leaf => |l| switch (l.surface) {
            .ssh => |s| s,
            .local_shell => return error.UnexpectedShell,
        },
        .split => return error.UnexpectedSplit,
    };
    try std.testing.expectEqualStrings("admin@bastion.example.com:2200", ssh.proxy_jump);
}

test "session_persist: SSH leaf without a proxy jump field defaults to empty" {
    const allocator = std.testing.allocator;

    // Older session files predate the proxy_jump field; they must still load.
    const json =
        \\{ "active_tab": 0, "tabs": [ { "title_override": null, "focused_leaf": 0,
        \\  "zoomed_leaf": null, "ai_session_id": null,
        \\  "tree": { "leaf": { "surface": { "ssh": {
        \\    "cwd": null, "user": "root", "host": "legacy.box", "port": 22 } } } } } ] }
    ;
    var parsed = try loadSessionFromString(allocator, json);
    defer parsed.deinit();

    const ssh = switch (parsed.value.tabs[0].tree) {
        .leaf => |l| switch (l.surface) {
            .ssh => |s| s,
            .local_shell => return error.UnexpectedShell,
        },
        .split => return error.UnexpectedSplit,
    };
    try std.testing.expectEqualStrings("", ssh.proxy_jump);
}

test "session_persist: corrupt JSON returns error" {
    const allocator = std.testing.allocator;
    const bad_inputs = [_][]const u8{
        "",
        "{ broken",
        "not json at all",
        "{\"version\": \"not a number\"}",
        "[1,2,3]",
    };
    for (bad_inputs) |bad| {
        if (loadSessionFromString(allocator, bad)) |*ok| {
            var pm = ok.*;
            pm.deinit();
            std.debug.print("expected error for input: {s}\n", .{bad});
            return error.ExpectedFailure;
        } else |_| {
            // any error is acceptable
        }
    }
}

test "session_persist: parses JSON with extra unknown fields" {
    const allocator = std.testing.allocator;
    const future_json =
        \\{
        \\  "version": 1,
        \\  "active_tab": 0,
        \\  "future_thing": "hello",
        \\  "tabs": [
        \\    {
        \\      "title_override": null,
        \\      "focused_leaf": 0,
        \\      "zoomed_leaf": null,
        \\      "extra_per_tab": 42,
        \\      "tree": { "leaf": { "surface": { "local_shell": { "cwd": null, "command": null } } } }
        \\    }
        \\  ]
        \\}
    ;
    var parsed = try loadSessionFromString(allocator, future_json);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.value.tabs.len);
}

test "session_persist: I1 — serialized SSH leaf contains no 'password' substring" {
    const allocator = std.testing.allocator;

    const leaf = NodeSnap{ .leaf = .{ .surface = .{ .ssh = .{
        .cwd = "/etc",
        .user = "admin",
        .host = "vault.example.com",
        .port = 22,
    } } } };
    const tabs = [_]TabSnap{.{ .focused_leaf = 0, .tree = leaf }};
    const session: Session = .{ .active_tab = 0, .tabs = @constCast(&tabs) };

    const json = try dumpSessionToString(allocator, session);
    defer allocator.free(json);

    if (std.mem.indexOf(u8, json, "password") != null) {
        std.debug.print("\n[I1 violation] serialized JSON contained 'password':\n{s}\n", .{json});
        return error.PasswordSerialized;
    }
    if (std.mem.indexOf(u8, json, "secret") != null) return error.SecretSerialized;
}

test "session_persist: normalize() clamps ratios and indices" {
    const allocator = std.testing.allocator;
    const json =
        \\{
        \\  "version": 1,
        \\  "active_tab": 999,
        \\  "tabs": [
        \\    {
        \\      "focused_leaf": 999,
        \\      "zoomed_leaf": 999,
        \\      "tree": {
        \\        "split": {
        \\          "layout": "horizontal",
        \\          "ratio": -0.5,
        \\          "left":  { "leaf": { "surface": { "local_shell": { "cwd": null, "command": null } } } },
        \\          "right": { "leaf": { "surface": { "local_shell": { "cwd": null, "command": null } } } }
        \\        }
        \\      }
        \\    }
        \\  ]
        \\}
    ;
    var parsed = try loadSessionFromString(allocator, json);
    defer parsed.deinit();

    normalize(&parsed.value);

    try std.testing.expectEqual(@as(u32, 0), parsed.value.active_tab);
    const tab0 = parsed.value.tabs[0];
    try std.testing.expectEqual(@as(u32, 0), tab0.focused_leaf);
    try std.testing.expect(tab0.zoomed_leaf == null);
    const sp = switch (tab0.tree) {
        .split => |s| s,
        .leaf => return error.UnexpectedLeaf,
    };
    try std.testing.expect(sp.ratio >= 0.05 and sp.ratio <= 0.95);
}

test "session_persist: normalize() clamps ratio above 1" {
    const allocator = std.testing.allocator;
    const json =
        \\{ "version": 1, "active_tab": 0, "tabs": [
        \\  { "focused_leaf": 0, "zoomed_leaf": null, "tree": {
        \\    "split": { "layout": "vertical", "ratio": 5.0,
        \\      "left":  { "leaf": { "surface": { "local_shell": {} } } },
        \\      "right": { "leaf": { "surface": { "local_shell": {} } } }
        \\  } } } ] }
    ;
    var parsed = try loadSessionFromString(allocator, json);
    defer parsed.deinit();
    normalize(&parsed.value);
    const sp = switch (parsed.value.tabs[0].tree) {
        .split => |s| s,
        else => return error.UnexpectedLeaf,
    };
    try std.testing.expect(sp.ratio <= 0.95);
}

/// Format the SSH command suffix for a persisted Pi session. The returned
/// slice is appended to the already-built `ssh` command in `buf`.
pub fn formatPiRemoteSessionCommand(
    allocator: std.mem.Allocator,
    buf: []u8,
    cwd: ?[]const u8,
    path: []const u8,
) ![]const u8 {
    const escaped_path = try shellSingleQuoteEscape(allocator, path);
    defer allocator.free(escaped_path);
    if (cwd) |cwd_value| {
        const escaped_cwd = try shellSingleQuoteEscape(allocator, cwd_value);
        defer allocator.free(escaped_cwd);
        return std.mem.print(buf, " \\\"cd '{s}' 2>/dev/null && exec pi --session '{s}'\\\"", .{ escaped_cwd, escaped_path });
    }
    return std.mem.print(buf, " \\\"exec pi --session '{s}'\\\"", .{escaped_path});
}

test "formatPiRemoteSessionCommand preserves remote cwd and session path" {
    var buf: [512]u8 = undefined;
    const with_cwd = try formatPiRemoteSessionCommand(std.testing.allocator, &buf, "/home/pi/project with space", "/home/pi/.pi/agent/sessions/a.jsonl");
    try std.testing.expectEqualStrings(" \\\"cd '/home/pi/project with space' 2>/dev/null && exec pi --session '/home/pi/.pi/agent/sessions/a.jsonl'\\\"", with_cwd);
    const without_cwd = try formatPiRemoteSessionCommand(std.testing.allocator, &buf, null, "/home/pi/.pi/agent/sessions/a.jsonl");
    try std.testing.expectEqualStrings(" \\\"exec pi --session '/home/pi/.pi/agent/sessions/a.jsonl'\\\"", without_cwd);
}

/// Escape a path so that wrapping it in single quotes (`'...'`) produces a
/// single shell argument. Inside single quotes, only the closing quote needs
/// special handling: `'` becomes `'\''` (close, escape, reopen).
/// The caller is responsible for adding the surrounding single quotes.
pub fn shellSingleQuoteEscape(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);
    for (input) |c| {
        if (c == '\'') {
            try out.appendSlice(allocator, "'\\''");
        } else {
            try out.append(allocator, c);
        }
    }
    return out.toOwnedSlice(allocator);
}

test "session_persist: shellSingleQuoteEscape handles common paths" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "/var/log", .want = "/var/log" },
        .{ .in = "/home/x'z", .want = "/home/x'\\''z" },
        .{ .in = "/tmp/with space", .want = "/tmp/with space" },
        .{ .in = "/p/with\"$\\back", .want = "/p/with\"$\\back" },
        .{ .in = "", .want = "" },
    };
    for (cases) |c| {
        const got = try shellSingleQuoteEscape(allocator, c.in);
        defer allocator.free(got);
        try std.testing.expectEqualStrings(c.want, got);
    }
}

/// Serialize and replace-safely write the session to `path`.
/// On any I/O failure, log a warning and return the error; callers in the
/// close path swallow the error.
pub fn dumpSession(allocator: std.mem.Allocator, path: []const u8, session: Session) !void {
    const json = try dumpSessionToString(allocator, session);
    defer allocator.free(json);

    if (std.fs.path.dirname(path)) |dir| {
        std.Io.Dir.cwd().createDirPath(app_io.io(), dir) catch |err| {
            log.warn("failed to create session dir {s}: {}", .{ dir, err });
            return err;
        };
    }

    // A command line can hold a secret.
    const private = for (session.tabs) |*tab| {
        if (hasRerun(&tab.tree)) break true;
    } else false;
    try platform_atomic_file.writeFileReplaceSafeWithOptions(path, json, if (private) .{ .mode = 0o600 } else .{});
}

/// Read and parse the session file. Returns null on any failure (missing,
/// corrupt, empty), and renames a corrupt file to `path.bak` so the next
/// launch starts clean. Callers own the returned `std.json.Parsed` and must
/// call `.deinit()`.
pub fn loadSession(
    allocator: std.mem.Allocator,
    path: []const u8,
) !?std.json.Parsed(Session) {
    const bytes = std.Io.Dir.cwd().readFileAlloc(app_io.io(), path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => {
            log.warn("failed to read {s}: {}", .{ path, err });
            return null;
        },
    };
    defer allocator.free(bytes);

    const parsed = loadSessionFromString(allocator, bytes) catch |err| {
        log.warn("session.json corrupt ({}); renaming to .bak", .{err});
        const bak = std.mem.concat(allocator, u8, &.{ path, ".bak" }) catch return null;
        defer allocator.free(bak);
        std.Io.Dir.cwd().rename(path, .cwd(), bak, app_io.io()) catch |rerr| {
            log.warn("failed to rename {s} to .bak: {}", .{ path, rerr });
        };
        return null;
    };
    if (parsed.value.tabs.len == 0) {
        var p = parsed;
        p.deinit();
        return null;
    }
    return parsed;
}

test "session_persist: dumpSession writes atomically and loadSession reads back" {
    const allocator = std.testing.allocator;

    var tmpdir = std.testing.tmpDir(.{});
    defer tmpdir.cleanup();

    const realpath = try tmpdir.dir.realPathFileAlloc(app_io.io(), ".", allocator);
    defer allocator.free(realpath);
    const path = try std.fs.path.join(allocator, &.{ realpath, "sess.json" });
    defer allocator.free(path);

    const leaf = NodeSnap{ .leaf = .{ .surface = .{ .local_shell = .{ .cwd = "/x" } } } };
    const tabs = [_]TabSnap{.{ .focused_leaf = 0, .tree = leaf }};
    const session: Session = .{ .active_tab = 0, .tabs = @constCast(&tabs) };

    try dumpSession(allocator, path, session);

    var loaded = try loadSession(allocator, path);
    defer {
        if (loaded) |*l| {
            var lm = l.*;
            lm.deinit();
        }
    }
    try std.testing.expect(loaded != null);
    try std.testing.expectEqual(@as(usize, 1), loaded.?.value.tabs.len);

    // Verify no .tmp leftover
    const tmp_path = try std.mem.concat(allocator, u8, &.{ path, ".tmp" });
    defer allocator.free(tmp_path);
    const tmp_exists = blk: {
        std.Io.Dir.cwd().access(app_io.io(), tmp_path, .{}) catch break :blk false;
        break :blk true;
    };
    try std.testing.expect(!tmp_exists);
}

test "session_persist: corrupt file is renamed to .bak and loadSession returns null" {
    const allocator = std.testing.allocator;
    var tmpdir = std.testing.tmpDir(.{});
    defer tmpdir.cleanup();

    const realpath = try tmpdir.dir.realPathFileAlloc(app_io.io(), ".", allocator);
    defer allocator.free(realpath);
    const path = try std.fs.path.join(allocator, &.{ realpath, "sess.json" });
    defer allocator.free(path);

    {
        const f = try std.Io.Dir.cwd().createFile(app_io.io(), path, .{ .truncate = true });
        defer f.close(app_io.io());
        try f.writeStreamingAll(app_io.io(), "{ totally broken");
    }

    const result = try loadSession(allocator, path);
    try std.testing.expect(result == null);

    const bak = try std.mem.concat(allocator, u8, &.{ path, ".bak" });
    defer allocator.free(bak);
    try std.Io.Dir.cwd().access(app_io.io(), bak, .{}); // should exist; throws if missing

    const orig_exists = blk: {
        std.Io.Dir.cwd().access(app_io.io(), path, .{}) catch break :blk false;
        break :blk true;
    };
    try std.testing.expect(!orig_exists);
}

test "TabSnap copilot fields round-trip through JSON" {
    const allocator = std.testing.allocator;
    const snap = TabSnap{
        .tree = .{ .leaf = .{ .surface = .{ .local_shell = .{} } } },
        .copilot_session_id = "copilot-7",
        .copilot_visible = true,
    };
    const json = try std.json.Stringify.valueAlloc(allocator, snap, .{});
    defer allocator.free(json);

    const parsed = try std.json.parseFromSlice(TabSnap, allocator, json, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("copilot-7", parsed.value.copilot_session_id.?);
    try std.testing.expect(parsed.value.copilot_visible);
}

test "old TabSnap without copilot fields parses to null/false" {
    const allocator = std.testing.allocator;
    const json =
        \\{"tree":{"leaf":{"surface":{"local_shell":{}}}}}
    ;
    const parsed = try std.json.parseFromSlice(TabSnap, allocator, json, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    try std.testing.expectEqual(@as(?[]const u8, null), parsed.value.copilot_session_id);
    try std.testing.expect(!parsed.value.copilot_visible);
}

test "session snapshot network proxy round-trips without persisting commands or secrets" {
    const allocator = std.testing.allocator;
    const snap = SurfaceSnap.SshSnap{ .user = "alice", .host = "host.test", .network_proxy_type = "socks5", .network_proxy_host = "127.0.0.1", .network_proxy_port = "7897" };
    const json = try std.json.Stringify.valueAlloc(allocator, snap, .{});
    defer allocator.free(json);
    const parsed = try std.json.parseFromSlice(SurfaceSnap.SshSnap, allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("socks5", parsed.value.network_proxy_type);
    try std.testing.expectEqualStrings("127.0.0.1", parsed.value.network_proxy_host);
    try std.testing.expectEqualStrings("7897", parsed.value.network_proxy_port);
    try std.testing.expect(std.mem.indexOf(u8, json, "ProxyCommand") == null);
    const old = try std.json.parseFromSlice(SurfaceSnap.SshSnap, allocator, "{\"user\":\"alice\",\"host\":\"host.test\"}", .{});
    defer old.deinit();
    try std.testing.expectEqualStrings("", old.value.network_proxy_type);
}
