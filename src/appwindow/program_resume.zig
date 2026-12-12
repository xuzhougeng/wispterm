//! Match a live pane to its saved leaf by split-tree position. Run only on
//! shutdown or after a complete startup tab succeeds, never for recipes/undo.
const std = @import("std");
const Tree = @import("../split_tree.zig");
const persist = @import("../session_persist.zig");
const program = @import("../terminal_agents/program_resume.zig");
const activity = &@import("../ctl/activity.zig").shared;
const pty_command = @import("../platform/pty_command.zig");

pub fn capture(arena: std.mem.Allocator, tree: *const Tree, snapshot: *persist.NodeSnap) void {
    walk(tree, .root, snapshot, .{ .capture = arena });
}

pub fn restore(tree: *const Tree, snapshot: *persist.NodeSnap, command: pty_command.CommandLine) void {
    var buf: [1024]u8 = undefined;
    if (!program.interactiveShell(pty_command.commandLineDisplay(command, &buf))) return;
    walk(tree, .root, snapshot, .restore);
}

const Action = union(enum) { capture: std.mem.Allocator, restore };

fn walk(tree: *const Tree, handle: Tree.Node.Handle, snapshot: *persist.NodeSnap, action: Action) void {
    switch (tree.nodes[handle.idx()]) {
        .split => |split| {
            if (snapshot.* != .split) return;
            walk(tree, split.left, snapshot.split.left, action);
            walk(tree, split.right, snapshot.split.right, action);
        },
        .leaf => |pane| {
            const surface = pane.surface() orelse return;
            if (snapshot.* != .leaf or snapshot.leaf.kind != .terminal or snapshot.leaf.surface != .local_shell) return;
            const shell = &snapshot.leaf.surface.local_shell;
            if (!surface.ctl_tracked or surface.launchKind() != .local or shell.command != null or
                shell.pi_launch_kind != .local or shell.pi_session_path != null) return;
            switch (action) {
                .capture => |arena| {
                    const launch = surface.command.launchId() orelse return;
                    const binding = activity.resumeBinding(arena, surface.remote_id, launch) orelse return;
                    if (!program.validCwd(binding.cwd)) return;
                    const saved: program.Program = .{
                        .agent = @tagName(binding.session.provider),
                        .session_id = arena.dupe(u8, binding.session.idSlice()) catch return,
                    };
                    if (saved.key() == null) return;
                    // The agent may have been started with --cd, independently
                    // of the parent prompt's last OSC 7 working directory.
                    shell.cwd = binding.cwd;
                    shell.program = saved;
                },
                .restore => {
                    const saved = shell.program orelse return;
                    var buf: [128]u8 = undefined;
                    const input = saved.startupInput(shell.cwd orelse return, &buf) orelse return;
                    _ = surface.queueInput(input);
                },
            }
        },
    }
}
