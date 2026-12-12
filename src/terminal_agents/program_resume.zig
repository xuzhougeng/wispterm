//! Startup-only program metadata. Never persist a command or infer a session
//! from a title, a project directory, or the most recently modified history.
const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("../ctl/protocol.zig");
const history = @import("sessions/resume.zig");
const login_shell = @import("../platform/login_shell.zig");

pub const Program = struct {
    agent: []const u8 = "",
    session_id: []const u8 = "",

    // Invalid optional metadata must not lose the surrounding pane or tab.
    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Program {
        const value = try std.json.innerParse(std.json.Value, allocator, source, options);
        if (value != .object) return .{};
        const agent = value.object.get("agent") orelse return .{};
        const id = value.object.get("session_id") orelse return .{};
        if (agent != .string or id != .string) return .{};
        return .{ .agent = agent.string, .session_id = id.string };
    }

    pub const Key = struct { provider: protocol.Provider, id: [36]u8 };

    // Both CLIs can also accept human-readable search terms. Restrict
    // unattended resume to complete UUIDs, even for hand-edited snapshots.
    pub fn key(self: Program) ?Key {
        const provider = std.meta.stringToEnum(protocol.Provider, self.agent) orelse return null;
        if (self.session_id.len != 36) return null;
        var nonzero = false;
        var id: [36]u8 = undefined;
        for (self.session_id, 0..) |c, i| {
            switch (i) {
                8, 13, 18, 23 => if (c != '-') return null,
                else => {
                    if (!std.ascii.isHex(c)) return null;
                    if (c != '0') nonzero = true;
                },
            }
            id[i] = std.ascii.toLower(c);
        }
        return if (nonzero) .{ .provider = provider, .id = id } else null;
    }

    /// The PTY receives cwd separately, never as part of shell input.
    pub fn startupInput(self: Program, cwd: []const u8, buf: []u8) ?[]const u8 {
        const provider = (self.key() orelse return null).provider;
        if (!validCwd(cwd) or buf.len == 0) return null;
        const command = history.resumeCommand(.{
            .provider = if (provider == .codex) .codex else .claude,
            .session_id = self.session_id,
            .project_dir = cwd,
            .resume_kind = if (provider == .codex) .codex_resume else .claude_resume,
            .title = "",
            .source_path = "",
        }, buf[0 .. buf.len - 1]) catch return null;
        buf[command.len] = '\r';
        return buf[0 .. command.len + 1];
    }
};

pub fn validCwd(cwd: []const u8) bool {
    if (std.mem.indexOfAny(u8, cwd, "\x00\r\n") != null or !std.fs.path.isAbsolute(cwd)) return false;
    if (builtin.os.tag == .windows) {
        // Exclude guest paths and drive-relative paths.
        return cwd.len >= 3 and std.ascii.isAlphabetic(cwd[0]) and cwd[1] == ':' and
            (cwd[2] == '\\' or cwd[2] == '/');
    }
    return true;
}

pub fn interactiveShell(command: []const u8) bool {
    var path = std.mem.trim(u8, command, " \t");
    const quoted = path.len >= 2 and path[0] == '"' and path[path.len - 1] == '"';
    if (quoted) path = path[1 .. path.len - 1];
    if (std.mem.indexOfAny(u8, path, "\"\t\r\n") != null) return false;
    if (!quoted and std.mem.indexOfScalar(u8, path, ' ') != null) return false;
    if (builtin.os.tag != .windows) return login_shell.loginShellBasename(path) != null;
    const base = std.fs.path.basename(path);
    for ([_][]const u8{ "cmd", "cmd.exe", "powershell", "powershell.exe", "pwsh", "pwsh.exe" }) |shell| {
        if (std.ascii.eqlIgnoreCase(base, shell)) return true;
    }
    return false;
}

test "startup input only uses an exact provider UUID and never interpolates the project path" {
    const id = "019abcde-1234-7456-a890-123456789abc";
    const cwd = if (builtin.os.tag == .windows) "C:\\work space & tools" else "/work space/$(echo hidden)";
    var buf: [128]u8 = undefined;
    var program: Program = .{ .agent = "codex", .session_id = id };
    try std.testing.expectEqualStrings("codex resume " ++ id ++ "\r", program.startupInput(cwd, &buf).?);
    program.agent = "claude_code";
    try std.testing.expectEqualStrings("claude --resume " ++ id ++ "\r", program.startupInput(cwd, &buf).?);
    try std.testing.expect(program.startupInput("relative", &buf) == null);
    try std.testing.expect(program.startupInput(cwd, buf[0..5]) == null);
    program.agent = "unknown";
    try std.testing.expect(program.startupInput(cwd, &buf) == null);
    program.agent = "codex";
    for ([_][]const u8{ "", "--last", "latest", "019abcde", id ++ "\r", "00000000-0000-0000-0000-000000000000", "019abcde-1234-7456-a890-12345678;abc" }) |bad| {
        program.session_id = bad;
        try std.testing.expect(program.startupInput(cwd, &buf) == null);
    }
}

test "never type into a custom command, remote client or shell script" {
    try std.testing.expect(interactiveShell(if (builtin.os.tag == .windows) "\"C:\\Program Files\\PowerShell\\7\\pwsh.exe\"" else "/bin/zsh"));
    for ([_][]const u8{ "", "ssh host", "wsl.exe", "codex", "bash -c /bin/sh", "cmd.exe /c foo", "pwsh.exe -Command C:\\tools\\cmd.exe" }) |cmd| {
        try std.testing.expect(!interactiveShell(cmd));
    }
}
