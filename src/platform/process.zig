const app_io = @import("../runtime.zig");
const std = @import("std");
const builtin = @import("builtin");
const platform_dirs = @import("dirs.zig");
const shared = @import("process_shared.zig");

pub const Backend = enum {
    windows,
    posix,
};

pub fn backendForOs(os_tag: std.Target.Os.Tag) Backend {
    return switch (os_tag) {
        .windows => .windows,
        else => .posix,
    };
}

const impl = switch (backendForOs(builtin.os.tag)) {
    .windows => @import("process_windows.zig"),
    .posix => @import("process_posix.zig"),
};

pub const DetachedSpawnOptions = shared.DetachedSpawnOptions;
pub const SSH_ASKPASS_PASSWORD_ENV = "WISPTERM_SSH_PASSWORD";
pub const SSH_ASKPASS_MARKER_ENV = "WISPTERM_SSH_ASKPASS";
pub const SSH_ASKPASS_MARKER_VALUE = "1";

pub const SshAskPassHelperKind = enum {
    helper_exe,
    script,
};

const LocalShell = enum {
    posix_shell,
    pwsh,
    legacy_powershell,
    command_prompt,
};

pub const LocalShellArgv = struct {
    argv: [4][]const u8,
    len: usize,

    pub fn slice(self: *const LocalShellArgv) []const []const u8 {
        return self.argv[0..self.len];
    }
};

fn localShellCommandArgvForOs(os_tag: std.Target.Os.Tag, shell: LocalShell, command: []const u8) LocalShellArgv {
    return switch (shell) {
        .posix_shell => .{ .argv = .{ "sh", "-lc", command, "" }, .len = 3 },
        .pwsh => .{ .argv = .{ if (os_tag == .windows) "pwsh.exe" else "pwsh", "-NoProfile", "-Command", command }, .len = 4 },
        .legacy_powershell => .{ .argv = .{ if (os_tag == .windows) "powershell.exe" else "powershell", "-NoProfile", "-Command", command }, .len = 4 },
        .command_prompt => .{ .argv = .{ "cmd.exe", "/C", command, "" }, .len = 3 },
    };
}

fn localShellFallbackForOs(os_tag: std.Target.Os.Tag, index: usize) ?LocalShell {
    return switch (os_tag) {
        .windows => switch (index) {
            0 => .pwsh,
            1 => .legacy_powershell,
            2 => .command_prompt,
            else => null,
        },
        else => switch (index) {
            0 => .posix_shell,
            else => null,
        },
    };
}

pub fn localShellFallbackCommandArgv(index: usize, command: []const u8) ?LocalShellArgv {
    return localShellFallbackCommandArgvForOs(builtin.os.tag, index, command);
}

pub fn localShellFallbackCommandArgvForOs(os_tag: std.Target.Os.Tag, index: usize, command: []const u8) ?LocalShellArgv {
    const shell = localShellFallbackForOs(os_tag, index) orelse return null;
    return localShellCommandArgvForOs(os_tag, shell, command);
}

pub fn localCommandToolName() []const u8 {
    return localCommandToolNameForOs(builtin.os.tag);
}

pub fn localCommandToolNameForOs(os_tag: std.Target.Os.Tag) []const u8 {
    return if (os_tag == .windows) "powershell_exec" else "shell_exec";
}

pub fn localCommandToolDescription() []const u8 {
    return localCommandToolDescriptionForOs(builtin.os.tag);
}

pub fn localCommandToolDescriptionForOs(os_tag: std.Target.Os.Tag) []const u8 {
    return if (os_tag == .windows)
        "Run a local PowerShell command on Windows and return stdout, stderr, and exit status. When 'cwd' is omitted, the command runs in the conversation's working directory, so place downloads and clones there by default."
    else
        "Run a local POSIX shell command and return stdout, stderr, and exit status. When 'cwd' is omitted, the command runs in the conversation's working directory, so place downloads and clones there by default.";
}

pub fn localCommandApprovalLabel() []const u8 {
    return localCommandApprovalLabelForOs(builtin.os.tag);
}

pub fn localCommandApprovalLabelForOs(os_tag: std.Target.Os.Tag) []const u8 {
    return if (os_tag == .windows) "Run local PowerShell command" else "Run local shell command";
}

pub fn localCommandDeniedReason() []const u8 {
    return localCommandDeniedReasonForOs(builtin.os.tag);
}

pub fn localCommandDeniedReasonForOs(os_tag: std.Target.Os.Tag) []const u8 {
    return if (os_tag == .windows) "operator rejected local PowerShell command" else "operator rejected local shell command";
}

pub fn localCommandFailureLabel() []const u8 {
    return localCommandFailureLabelForOs(builtin.os.tag);
}

pub fn localCommandFailureLabelForOs(os_tag: std.Target.Os.Tag) []const u8 {
    return if (os_tag == .windows) "PowerShell" else "shell";
}

pub const WaitForPidDiagnostic = shared.WaitForPidDiagnostic;

pub fn currentProcessId() u32 {
    return impl.currentProcessId();
}

pub fn waitForPid(pid: u32, timeout_ms: u32, diagnostic: ?*WaitForPidDiagnostic) !void {
    return impl.waitForPid(pid, timeout_ms, diagnostic);
}

test "platform process exposes current process id" {
    try std.testing.expectEqual(u32, @typeInfo(@TypeOf(currentProcessId)).@"fn".return_type.?);
}

pub const ChildExit = shared.ChildExit;

/// Poll a child for exit, blocking up to `timeout_ms`. On POSIX this reaps the
/// zombie (so the caller must take std.process.Child.wait()'s term-already-set
/// fast path rather than waitpid()-ing again). On Windows the process object is
/// not consumed.
pub fn childExited(id: std.process.Child.Id, timeout_ms: u32) ChildExit {
    return impl.childExited(id, timeout_ms);
}

pub fn terminateChild(id: std.process.Child.Id) void {
    impl.terminateChild(id);
}

/// Best-effort current working directory of a live process by pid (caller owns
/// the returned slice). Used to resolve relative preview paths for shells that
/// don't emit OSC 7. macOS/Linux query the OS; Windows returns null.
pub fn processCwd(allocator: std.mem.Allocator, pid: i32) ?[]u8 {
    return impl.processCwd(allocator, pid);
}

pub const PipeWriteError = shared.PipeWriteError;

pub fn writeAllToPipe(file: std.Io.File, data: []const u8) PipeWriteError!void {
    return impl.writeAllToPipe(file, data);
}

pub fn sshAskPassScriptBodyForOs(os_tag: std.Target.Os.Tag) []const u8 {
    return switch (os_tag) {
        .windows => "@echo off\r\n" ++
            "powershell.exe -NoLogo -NoProfile -Command \"[Console]::Out.Write($env:" ++ SSH_ASKPASS_PASSWORD_ENV ++ ")\"\r\n",
        else => "#!/bin/sh\n" ++
            "printf %s \"$" ++ SSH_ASKPASS_PASSWORD_ENV ++ "\"\n",
    };
}

pub fn sshAskPassHelperKindForOs(os_tag: std.Target.Os.Tag) SshAskPassHelperKind {
    return if (os_tag == .windows) .helper_exe else .script;
}

pub fn sshAskPassHelperExeNameForOs(os_tag: std.Target.Os.Tag) ?[]const u8 {
    return switch (os_tag) {
        .windows => "wispterm-ssh-askpass.exe",
        else => null,
    };
}

pub fn sshAskPassHelperPathFromSelfPath(
    allocator: std.mem.Allocator,
    os_tag: std.Target.Os.Tag,
    self_path: []const u8,
) ![]u8 {
    const helper_name = sshAskPassHelperExeNameForOs(os_tag) orelse return error.NoHelperExecutable;
    const self_dir = dirnameForOs(os_tag, self_path) orelse ".";
    return joinChildForOs(allocator, os_tag, self_dir, helper_name);
}

fn dirnameForOs(os_tag: std.Target.Os.Tag, path: []const u8) ?[]const u8 {
    return if (os_tag == .windows) std.fs.path.dirnameWindows(path) else std.fs.path.dirnamePosix(path);
}

fn joinChildForOs(
    allocator: std.mem.Allocator,
    os_tag: std.Target.Os.Tag,
    parent: []const u8,
    child: []const u8,
) ![]u8 {
    const windows = os_tag == .windows;
    const sep: u8 = if (windows) blk: {
        if (std.mem.indexOfScalar(u8, parent, '\\') != null) break :blk '\\';
        if (std.mem.indexOfScalar(u8, parent, '/') != null) break :blk '/';
        break :blk '\\';
    } else '/';
    const parent_ends_sep = parent.len > 0 and if (windows)
        (parent[parent.len - 1] == '\\' or parent[parent.len - 1] == '/')
    else
        parent[parent.len - 1] == '/';
    if (parent_ends_sep) return allocator.print("{s}{s}", .{ parent, child });
    return allocator.print("{s}{c}{s}", .{ parent, sep, child });
}

pub fn sshAskPassScriptPath(allocator: std.mem.Allocator) ?[]const u8 {
    const temp = platform_dirs.tempDir(allocator) catch return null;
    defer allocator.free(temp);
    return sshAskPassScriptPathFromTempDirForOs(allocator, builtin.os.tag, temp) catch null;
}

pub fn sshAskPassScriptPathFromTempDirForOs(
    allocator: std.mem.Allocator,
    os_tag: std.Target.Os.Tag,
    temp_dir: []const u8,
) ![]const u8 {
    const basename = switch (os_tag) {
        .windows => "wispterm-ssh-askpass.cmd",
        else => "wispterm-ssh-askpass.sh",
    };
    return std.fs.path.join(allocator, &.{ temp_dir, basename });
}

pub fn ensureSshAskPassScript(allocator: std.mem.Allocator) ?[]const u8 {
    if (sshAskPassHelperKindForOs(builtin.os.tag) == .helper_exe) {
        const self_path = std.process.executablePathAlloc(app_io.io(), allocator) catch return null;
        defer allocator.free(self_path);
        return sshAskPassHelperPathFromSelfPath(allocator, builtin.os.tag, self_path) catch null;
    }

    const path = sshAskPassScriptPath(allocator) orelse return null;
    errdefer allocator.free(path);

    const file = std.Io.Dir.createFileAbsolute(app_io.io(), path, .{ .truncate = true }) catch return null;
    defer file.close(app_io.io());

    file.writeStreamingAll(app_io.io(), sshAskPassScriptBodyForOs(builtin.os.tag)) catch return null;

    // POSIX: ssh refuses to run a SSH_ASKPASS helper that is not executable
    // and silently falls back to a tty password prompt. That breaks the
    // non-interactive ssh/scp that markdown preview and transfers spawn (no
    // tty -> no way to type the password), and even makes the interactive
    // connection prompt for the password by hand. Windows .cmd scripts run by
    // extension and need no mode bit. (createFileAbsolute leaves the file
    // mode at the umask default, so set it explicitly here.)
    if (builtin.os.tag != .windows) {
        file.setPermissions(app_io.io(), app_io.permissions(0o700)) catch {};
    }
    return path;
}

pub fn putSshAskPassEnv(map: *std.process.Environ.Map, askpass_path: []const u8, password: []const u8) !void {
    return putSshAskPassEnvForOs(builtin.os.tag, map, askpass_path, password);
}

pub fn putSshAskPassEnvForOs(
    os_tag: std.Target.Os.Tag,
    map: *std.process.Environ.Map,
    askpass_path: []const u8,
    password: []const u8,
) !void {
    try map.put("SSH_ASKPASS", askpass_path);
    try map.put("SSH_ASKPASS_REQUIRE", "force");
    try map.put("DISPLAY", "wispterm");
    try map.put(SSH_ASKPASS_PASSWORD_ENV, password);
    if (sshAskPassHelperKindForOs(os_tag) == .helper_exe) {
        try map.put(SSH_ASKPASS_MARKER_ENV, SSH_ASKPASS_MARKER_VALUE);
    }
}

test "platform process exposes wait-by-pid diagnostics API" {
    const diagnostic: WaitForPidDiagnostic = .{ .operation = "none", .code = 0 };

    try std.testing.expectEqualStrings("none", diagnostic.operation);
    try std.testing.expectEqual(@as(u32, 0), diagnostic.code);
    try std.testing.expectEqual(@as(?u32, null), diagnostic.wait_result);
    try std.testing.expectEqual(@as(usize, 3), @typeInfo(@TypeOf(waitForPid)).@"fn".param_types.len);
}

pub fn spawnDetached(allocator: std.mem.Allocator, argv: []const []const u8) !void {
    return spawnDetachedWithOptions(allocator, .{ .argv = argv });
}

pub fn spawnDetachedWithOptions(allocator: std.mem.Allocator, options: DetachedSpawnOptions) !void {
    return impl.spawnDetachedWithOptions(allocator, options);
}

test "platform process exposes typed detached spawn options" {
    const options = DetachedSpawnOptions{
        .argv = &.{ "wispterm.exe", "--detached" },
        .cwd = "C:/WispTerm",
        .create_no_window = true,
    };

    try std.testing.expectEqualStrings("wispterm.exe", options.argv[0]);
    try std.testing.expectEqualStrings("C:/WispTerm", options.cwd.?);
    try std.testing.expect(options.create_no_window);
    try std.testing.expectEqual(@as(usize, 2), @typeInfo(@TypeOf(spawnDetachedWithOptions)).@"fn".param_types.len);
}

test "platform process wait exposes a child exit poll API" {
    const ChildId = std.process.Child.Id;
    try std.testing.expect(@typeInfo(@TypeOf(childExited)).@"fn".param_types[0].? == ChildId);
    try std.testing.expect(@typeInfo(@TypeOf(childExited)).@"fn".param_types[1].? == u32);
    try std.testing.expect(@typeInfo(@TypeOf(childExited)).@"fn".return_type.? == ChildExit);
}

test "platform process exposes SSH askpass script helpers" {
    const script = sshAskPassScriptBodyForOs(.linux);
    try std.testing.expect(std.mem.indexOf(u8, script, "WISPTERM_SSH_PASSWORD") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "printf") != null);

    const path = try sshAskPassScriptPathFromTempDirForOs(std.testing.allocator, .linux, "/tmp");
    defer std.testing.allocator.free(path);
    const expected = try std.fs.path.join(std.testing.allocator, &.{ "/tmp", "wispterm-ssh-askpass.sh" });
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, path);
}

test "platform process selects helper exe askpass helper on Windows" {
    try std.testing.expectEqual(SshAskPassHelperKind.helper_exe, sshAskPassHelperKindForOs(.windows));
    try std.testing.expectEqual(SshAskPassHelperKind.script, sshAskPassHelperKindForOs(.linux));
    try std.testing.expectEqual(SshAskPassHelperKind.script, sshAskPassHelperKindForOs(.macos));

    const path = try sshAskPassHelperPathFromSelfPath(std.testing.allocator, .windows, "C:/WispTerm/wispterm.exe");
    defer std.testing.allocator.free(path);
    try std.testing.expectEqualStrings("C:/WispTerm/wispterm-ssh-askpass.exe", path);

    const native_path = try sshAskPassHelperPathFromSelfPath(std.testing.allocator, .windows, "C:\\WispTerm\\wispterm.exe");
    defer std.testing.allocator.free(native_path);
    try std.testing.expectEqualStrings("C:\\WispTerm\\wispterm-ssh-askpass.exe", native_path);
}

test "platform process marks Windows askpass env for self exe mode" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();

    try putSshAskPassEnvForOs(.windows, &env, "C:/WispTerm/WispTerm.exe", "secret");

    try std.testing.expectEqualStrings("C:/WispTerm/WispTerm.exe", env.get("SSH_ASKPASS").?);
    try std.testing.expectEqualStrings("force", env.get("SSH_ASKPASS_REQUIRE").?);
    try std.testing.expectEqualStrings("wispterm", env.get("DISPLAY").?);
    try std.testing.expectEqualStrings("secret", env.get(SSH_ASKPASS_PASSWORD_ENV).?);
    try std.testing.expectEqualStrings("1", env.get(SSH_ASKPASS_MARKER_ENV).?);
}

test "platform process owns child termination and pipe writes" {
    const ChildId = std.process.Child.Id;
    try std.testing.expect(@typeInfo(@TypeOf(terminateChild)).@"fn".param_types[0].? == ChildId);
    try std.testing.expectEqual(@as(usize, 2), @typeInfo(@TypeOf(writeAllToPipe)).@"fn".param_types.len);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var file = try tmp.dir.createFile(app_io.io(), "pipe-write.txt", .{ .read = true });
    defer file.close(app_io.io());

    try writeAllToPipe(file, "abc");

    var buf: [3]u8 = undefined;
    const read_len = try file.readPositionalAll(app_io.io(), &buf, 0);
    try std.testing.expectEqual(@as(usize, 3), read_len);
    try std.testing.expectEqualStrings("abc", &buf);
}

test "platform process builds local shell command argv fallbacks" {
    const command = "Get-Location";

    const pwsh = localShellCommandArgvForOs(.windows, .pwsh, command);
    try std.testing.expectEqual(@as(usize, 4), pwsh.slice().len);
    try std.testing.expectEqualStrings("pwsh.exe", pwsh.slice()[0]);
    try std.testing.expectEqualStrings("-NoProfile", pwsh.slice()[1]);
    try std.testing.expectEqualStrings("-Command", pwsh.slice()[2]);
    try std.testing.expectEqualStrings(command, pwsh.slice()[3]);

    const legacy = localShellCommandArgvForOs(.windows, .legacy_powershell, command);
    try std.testing.expectEqual(@as(usize, 4), legacy.slice().len);
    try std.testing.expectEqualStrings("powershell.exe", legacy.slice()[0]);
    try std.testing.expectEqualStrings("-NoProfile", legacy.slice()[1]);
    try std.testing.expectEqualStrings("-Command", legacy.slice()[2]);
    try std.testing.expectEqualStrings(command, legacy.slice()[3]);

    const prompt = localShellCommandArgvForOs(.windows, .command_prompt, command);
    try std.testing.expectEqual(@as(usize, 3), prompt.slice().len);
    try std.testing.expectEqualStrings("cmd.exe", prompt.slice()[0]);
    try std.testing.expectEqualStrings("/C", prompt.slice()[1]);
    try std.testing.expectEqualStrings(command, prompt.slice()[2]);

    const shell = localShellCommandArgvForOs(.linux, .posix_shell, "pwd");
    try std.testing.expectEqual(@as(usize, 3), shell.slice().len);
    try std.testing.expectEqualStrings("sh", shell.slice()[0]);
    try std.testing.expectEqualStrings("-lc", shell.slice()[1]);
    try std.testing.expectEqualStrings("pwd", shell.slice()[2]);
}

test "platform process selects local command tools and shell fallbacks by target OS" {
    try std.testing.expectEqualStrings("powershell_exec", localCommandToolNameForOs(.windows));
    try std.testing.expectEqualStrings("shell_exec", localCommandToolNameForOs(.linux));
    try std.testing.expectEqual(LocalShell.pwsh, localShellFallbackForOs(.windows, 0).?);
    try std.testing.expectEqual(LocalShell.legacy_powershell, localShellFallbackForOs(.windows, 1).?);
    try std.testing.expectEqual(LocalShell.posix_shell, localShellFallbackForOs(.linux, 0).?);

    const posix = localShellFallbackCommandArgvForOs(.linux, 0, "pwd").?;
    try std.testing.expectEqual(@as(usize, 3), posix.slice().len);
    try std.testing.expectEqualStrings("sh", posix.slice()[0]);
    try std.testing.expectEqualStrings("-lc", posix.slice()[1]);
    try std.testing.expectEqualStrings("pwd", posix.slice()[2]);

    const cmd = localShellFallbackCommandArgvForOs(.windows, 2, "echo ok").?;
    try std.testing.expectEqual(@as(usize, 3), cmd.slice().len);
    try std.testing.expectEqualStrings("cmd.exe", cmd.slice()[0]);
    try std.testing.expectEqualStrings("/C", cmd.slice()[1]);
    try std.testing.expectEqualStrings("echo ok", cmd.slice()[2]);

    try std.testing.expectEqual(@as(?LocalShellArgv, null), localShellFallbackCommandArgvForOs(.windows, 3, "echo ok"));
}

test "platform process exposes detached spawn API" {
    try std.testing.expectEqual(@as(usize, 2), @typeInfo(@TypeOf(spawnDetached)).@"fn".param_types.len);
    try std.testing.expect(@typeInfo(@TypeOf(spawnDetached)).@"fn".param_types[0].? == std.mem.Allocator);
    try std.testing.expect(@typeInfo(@TypeOf(spawnDetached)).@"fn".param_types[1].? == []const []const u8);
}

test "platform process selects backend by target OS" {
    try std.testing.expectEqual(Backend.windows, backendForOs(.windows));
    try std.testing.expectEqual(Backend.posix, backendForOs(.linux));
    try std.testing.expectEqual(Backend.posix, backendForOs(.macos));
}

test "local command tool description mentions the working-directory default" {
    const posix = localCommandToolDescriptionForOs(.linux);
    try std.testing.expect(std.mem.indexOf(u8, posix, "working directory") != null);
    const win = localCommandToolDescriptionForOs(.windows);
    try std.testing.expect(std.mem.indexOf(u8, win, "working directory") != null);
}

/// childExited consumes the POSIX wait status. A second waitpid would be
/// invalid. Windows still owns both process handles until Child.wait.
pub fn finishReapedChild(child: *std.process.Child) void {
    if (builtin.os.tag == .windows) {
        _ = child.wait(app_io.io()) catch {};
        return;
    }
    inline for (.{ "stdin", "stdout", "stderr" }) |name| {
        if (@field(child, name)) |pipe| pipe.close(app_io.io());
        @field(child, name) = null;
    }
    child.id = null;
}
