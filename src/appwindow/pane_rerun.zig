//! `wisptermctl run --persist`: what a startup snapshot keeps of such a pane,
//! and starting its command again. Only the snapshot written at shutdown has
//! it; recipes and Undo Close never start a command (see `recipe_store`).
const std = @import("std");
const runtime = @import("../runtime.zig");
const Config = @import("../config.zig");
const Surface = @import("../Surface.zig");
const Tree = @import("../split_tree.zig");
const persist = @import("../session_persist.zig");
const program = @import("../terminal_agents/program_resume.zig");
const protocol = @import("../ctl/protocol.zig");
const ctl_activity = @import("../ctl/activity.zig");
const pty_command = @import("../platform/pty_command.zig");

/// Add the commands to a finished snapshot of `tree`, matching panes to saved
/// leaves by position. Run after `program_resume.capture`: the command the
/// user asked to have started again wins over an agent session seen inside it.
pub fn capture(arena: std.mem.Allocator, tree: *const Tree, snapshot: *persist.NodeSnap) void {
    captureNode(arena, tree, .root, snapshot);
}

fn captureNode(arena: std.mem.Allocator, tree: *const Tree, handle: Tree.Node.Handle, snapshot: *persist.NodeSnap) void {
    switch (tree.nodes[handle.idx()]) {
        .split => |split| {
            if (snapshot.* != .split) return;
            captureNode(arena, tree, split.left, snapshot.split.left);
            captureNode(arena, tree, split.right, snapshot.split.right);
        },
        .leaf => |pane| {
            const surface = pane.surface() orelse return;
            if (!surface.persist) return;
            if (snapshot.* != .leaf or snapshot.leaf.kind != .terminal or snapshot.leaf.surface != .local_shell) return;
            const shell = &snapshot.leaf.surface.local_shell;
            shell.rerun = captureCommand(arena, surface) orelse return;
            // Where it was started, not where it has moved to since: the
            // command may name files relative to that directory.
            shell.cwd = launchCwd(arena, surface);
            shell.program = null;
            shell.pi_session_path = null;
        },
    }
}

fn captureCommand(arena: std.mem.Allocator, surface: *const Surface) ?persist.SurfaceSnap.RerunSnap {
    const line = pty_command.commandLineFromOwned(surface.respawn_command orelse return null);
    // Three bytes hold any UTF-16 unit in UTF-8.
    const command = pty_command.commandLineDisplay(line, arena.alloc(u8, line.len * 3) catch return null);
    if (command.len == 0) return null;
    const label = if (ctl_activity.shared.lookup(&surface.remote_id, false)) |job|
        arena.dupe(u8, job.label.slice()) catch return null
    else
        "";
    return .{ .command_line = command, .label = label };
}

/// The launch directory, absolute, or null when the child did not get one that
/// exists on this side (a WSL path on Windows) and so ran in the default one.
fn launchCwd(arena: std.mem.Allocator, surface: *const Surface) ?[]const u8 {
    const owned = surface.respawn_cwd orelse return dupeValid(arena, surface.getInitialCwd());
    const buf = arena.alloc(u8, owned.len * 3) catch return null;
    const cwd = pty_command.cwdToUtf8(buf, pty_command.cwdFromOwned(owned)) orelse return null;
    if (std.fs.path.isAbsolute(cwd)) return dupeValid(arena, cwd);
    var base_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = runtime.currentPath(&base_buf) catch return null;
    return dupeValid(arena, std.fs.path.resolve(arena, &.{ base, cwd }) catch return null);
}

fn dupeValid(arena: std.mem.Allocator, cwd: ?[]const u8) ?[]const u8 {
    const path = cwd orelse return null;
    return if (program.validCwd(path)) arena.dupe(u8, path) catch null else null;
}

/// How `restore` opens the pane.
pub const Launch = struct {
    command: pty_command.CommandLine,
    options: Options,

    pub const Options = struct {
        allocator: std.mem.Allocator,
        cols: u16,
        rows: u16,
        scrollback_limit: u32,
        cursor_style: Config.CursorStyle,
        cursor_blink: bool,
        cwd: pty_command.Cwd,
        terminal_capabilities: bool,
    };

    fn open(self: Launch) ?*Surface {
        const o = self.options;
        return Surface.init(o.allocator, o.cols, o.rows, self.command, o.scrollback_limit, o.cursor_style, o.cursor_blink, o.cwd, o.terminal_capabilities) catch |err| {
            std.log.scoped(.session_persist).warn("could not start a persisted command again: {}", .{err});
            return null;
        };
    }
};

/// Start a saved command again under its label. Null if that failed.
pub fn restore(saved: persist.SurfaceSnap.RerunSnap, options: Launch.Options) ?*Surface {
    const allocator = options.allocator;
    const owned = pty_command.allocCommandLineFromUtf8(allocator, saved.command_line) catch return null;
    defer pty_command.freeCommandLine(allocator, owned);
    // A label someone else took in the meantime is lost, not the pane.
    var label = protocol.Label.parse(saved.label) orelse protocol.Label{};
    if (!ctl_activity.shared.reserve(label)) label = .{};
    const surface = ctl_activity.withSpawnLabel(label, Launch.open, Launch{ .command = pty_command.commandLineFromOwned(owned), .options = options });
    ctl_activity.shared.finishSpawn(label, if (surface) |s| s.remote_id else null);
    if (surface) |s| s.persist = true;
    return surface;
}
