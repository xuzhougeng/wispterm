const winapi = @import("winapi.zig");
const app_io = @import("../runtime.zig");
const std = @import("std");
const windows = std.os.windows;
const ssh_connection = @import("../ssh/connection.zig");
const shell_env = @import("shell_env.zig");

const PseudoConsoleHandle = windows.HANDLE;
pub const CommandLineBuffer = [256]u16;
pub const CwdBuffer = [260]u16;
pub const CwdUnit = u16;
pub const CwdSlice = []const CwdUnit;
pub const CommandLine = [:0]const u16;
pub const Cwd = ?[*:0]const u16;
pub const OwnedCommandLine = [:0]u16;
pub const OwnedCwd = [:0]u16;

/// Coarse launch context used by platform-neutral terminal integrations.
pub const LaunchKind = enum {
    local,
    wsl,
    ssh,
};

pub const SshCommandOptions = struct {
    user: []const u8,
    host: []const u8,
    port: []const u8 = "",
    auth_method: ssh_connection.SshAuthMethod = .credentials,
    identity_file: []const u8 = "",
    password_auth: bool = false,
    legacy_algorithms: bool = false,
    proxy_jump: []const u8 = "",
    network_proxy: ssh_connection.network_proxy.Config = .{},
    remote_command: []const u8 = "",
    terminal_capabilities: bool = false,
};

const HANDLE = windows.HANDLE;
const INVALID_HANDLE_VALUE = windows.INVALID_HANDLE_VALUE;
const DWORD = windows.DWORD;
const BOOL = i32;

const wait_object_0: DWORD = 0x00000000;
const wait_timeout: DWORD = 0x00000102;
const infinite: DWORD = 0xFFFFFFFF;
const extended_startupinfo_present: DWORD = 0x00080000;
const create_unicode_environment: DWORD = 0x00000400;
const proc_thread_attribute_pseudoconsole: usize = 0x00020016;
const proc_thread_attribute_job_list: usize = 0x0002000D;

const SECURITY_ATTRIBUTES = extern struct {
    nLength: DWORD,
    lpSecurityDescriptor: ?*anyopaque,
    bInheritHandle: BOOL,
};

const STARTUPINFOEXW = extern struct {
    StartupInfo: windows.STARTUPINFOW,
    lpAttributeList: ?*anyopaque,
};

extern "kernel32" fn InitializeProcThreadAttributeList(
    lpAttributeList: ?*anyopaque,
    dwAttributeCount: DWORD,
    dwFlags: DWORD,
    lpSize: *usize,
) callconv(.winapi) BOOL;

extern "kernel32" fn UpdateProcThreadAttribute(
    lpAttributeList: ?*anyopaque,
    dwFlags: DWORD,
    Attribute: usize,
    lpValue: ?*const anyopaque,
    cbSize: usize,
    lpPreviousValue: ?*anyopaque,
    lpReturnSize: ?*usize,
) callconv(.winapi) BOOL;

extern "kernel32" fn DeleteProcThreadAttributeList(lpAttributeList: ?*anyopaque) callconv(.winapi) void;

extern "kernel32" fn CreateProcessW(
    lpApplicationName: ?[*:0]const u16,
    lpCommandLine: ?[*:0]u16,
    lpProcessAttributes: ?*SECURITY_ATTRIBUTES,
    lpThreadAttributes: ?*SECURITY_ATTRIBUTES,
    bInheritHandles: BOOL,
    dwCreationFlags: DWORD,
    lpEnvironment: ?*anyopaque,
    lpCurrentDirectory: ?[*:0]const u16,
    lpStartupInfo: *STARTUPINFOEXW,
    lpProcessInformation: *winapi.PROCESS_INFORMATION,
) callconv(.winapi) BOOL;

extern "kernel32" fn WaitForSingleObject(hHandle: windows.HANDLE, dwMilliseconds: DWORD) callconv(.winapi) DWORD;

extern "kernel32" fn GetExitCodeProcess(hProcess: windows.HANDLE, lpExitCode: *DWORD) callconv(.winapi) BOOL;

pub fn allocCommandLineFromUtf8(allocator: std.mem.Allocator, command: []const u8) !OwnedCommandLine {
    return std.unicode.utf8ToUtf16LeAllocZ(allocator, command);
}

pub fn freeCommandLine(allocator: std.mem.Allocator, command: OwnedCommandLine) void {
    allocator.free(command);
}

pub fn commandLineFromOwned(command: OwnedCommandLine) CommandLine {
    return command;
}

pub fn commandLineDisplay(command: CommandLine, out: []u8) []const u8 {
    const len = std.unicode.utf16LeToUtf8(out, command) catch return "";
    return out[0..len];
}

pub fn allocCwdFromUtf8(allocator: std.mem.Allocator, cwd: []const u8) !OwnedCwd {
    return std.unicode.utf8ToUtf16LeAllocZ(allocator, cwd);
}

pub fn freeCwd(allocator: std.mem.Allocator, cwd: OwnedCwd) void {
    allocator.free(cwd);
}

pub fn cwdFromOwned(cwd: OwnedCwd) Cwd {
    return cwd.ptr;
}

fn isUnsupportedShellCwd(path: []const u16) bool {
    if (path.len < 2) return false;
    if (path[0] != '\\' or path[1] != '\\') return false;
    return !(path.len >= 4 and path[2] == '?' and path[3] == '\\');
}

pub fn cwdFromBuffer(cwd_buf: *CwdBuffer, len: usize) Cwd {
    if (len >= cwd_buf.len) return null;
    if (isUnsupportedShellCwd(cwd_buf[0..len])) return null;
    cwd_buf[len] = 0;
    return @ptrCast(cwd_buf);
}

pub fn cwdFromUtf8(cwd_buf: *CwdBuffer, cwd: []const u8) Cwd {
    const len = std.unicode.utf8ToUtf16Le(cwd_buf[0 .. cwd_buf.len - 1], cwd) catch return null;
    return cwdFromBuffer(cwd_buf, len);
}

fn copyShellLiteral(out_buf: *CommandLineBuffer, lit: []const u16) usize {
    const len = @min(lit.len, out_buf.len - 1);
    @memcpy(out_buf[0..len], lit[0..len]);
    out_buf[len] = 0;
    return len;
}

pub fn resolveShellCommandLine(out_buf: *CommandLineBuffer, cmd: []const u8) usize {
    if (std.mem.eql(u8, cmd, "cmd")) {
        return copyShellLiteral(out_buf, std.unicode.utf8ToUtf16LeStringLiteral("cmd.exe"));
    } else if (std.mem.eql(u8, cmd, "powershell")) {
        return copyShellLiteral(out_buf, std.unicode.utf8ToUtf16LeStringLiteral("powershell.exe"));
    } else if (std.mem.eql(u8, cmd, "pwsh")) {
        return copyShellLiteral(out_buf, std.unicode.utf8ToUtf16LeStringLiteral("pwsh.exe"));
    } else if (std.mem.eql(u8, cmd, "wsl")) {
        return copyShellLiteral(out_buf, std.unicode.utf8ToUtf16LeStringLiteral("wsl.exe"));
    }

    const len = std.unicode.utf8ToUtf16Le(out_buf[0 .. out_buf.len - 1], cmd) catch 0;
    out_buf[len] = 0;
    return len;
}

pub fn detectDefaultShell(out: []u8) []const u8 {
    const value = "cmd";
    const len = @min(out.len, value.len);
    @memcpy(out[0..len], value[0..len]);
    return out[0..len];
}

fn commandLineLowerAscii(command: CommandLine, out: *[512]u8) []const u8 {
    const len = @min(command.len, out.len);
    for (command[0..len], 0..) |unit, i| {
        const ch: u8 = if (unit < 0x80) @intCast(unit) else ' ';
        out[i] = std.ascii.toLower(ch);
    }
    return out[0..len];
}

fn shellExecutableTokenAscii(raw: []const u8) []const u8 {
    var start: usize = 0;
    var end: usize = raw.len;

    while (end > start and raw[end - 1] == 0) : (end -= 1) {}
    while (start < end and (raw[start] == ' ' or raw[start] == '\t')) : (start += 1) {}
    if (start >= end) return raw[start..end];

    if (raw[start] == '"') {
        start += 1;
        var quote_end = start;
        while (quote_end < end and raw[quote_end] != '"') : (quote_end += 1) {}
        return raw[start..quote_end];
    }

    var exe_end = start;
    while (exe_end + 4 <= end) : (exe_end += 1) {
        if (std.mem.eql(u8, raw[exe_end .. exe_end + 4], ".exe")) {
            const after_exe = exe_end + 4;
            if (after_exe == end or raw[after_exe] == ' ' or raw[after_exe] == '\t') {
                return raw[start..after_exe];
            }
        }
    }

    var token_end = start;
    while (token_end < end and raw[token_end] != ' ' and raw[token_end] != '\t') : (token_end += 1) {}
    return raw[start..token_end];
}

fn shellBasenameAscii(raw: []const u8) []const u8 {
    const token = shellExecutableTokenAscii(raw);
    var start: usize = 0;
    for (token, 0..) |unit, idx| {
        if (unit == '\\' or unit == '/') start = idx + 1;
    }
    return token[start..];
}

fn shellCommandLooksLikePwsh(shell_cmd: CommandLine) bool {
    var lower_buf: [512]u8 = undefined;
    const lower = commandLineLowerAscii(shell_cmd, &lower_buf);
    const base = shellBasenameAscii(lower);
    return std.mem.eql(u8, base, "pwsh.exe") or std.mem.eql(u8, base, "pwsh");
}

pub fn shellCommandLooksLikeConfiguredLocalShell(shell_cmd: CommandLine) bool {
    var lower_buf: [512]u8 = undefined;
    const lower = commandLineLowerAscii(shell_cmd, &lower_buf);
    const base = shellBasenameAscii(lower);
    return shellCommandLooksLikePwsh(shell_cmd) or
        std.mem.eql(u8, base, "powershell.exe") or
        std.mem.eql(u8, base, "powershell");
}

pub fn configuredLocalShellCommandForShell(shell_cmd: CommandLine) []const u8 {
    if (shellCommandLooksLikePwsh(shell_cmd)) return "pwsh.exe";
    return "powershell.exe";
}

/// Always-present shell to fall back to when the preferred local shell
/// (PowerShell/pwsh) cannot be launched — e.g. PowerShell removed from PATH
/// (issue #65). cmd.exe ships with every Windows install.
pub fn guaranteedLocalShellCommand() []const u8 {
    return "cmd.exe";
}

pub fn tabCommandForKind(kind: []const u8, current_shell: CommandLine) ![]const u8 {
    if (std.ascii.eqlIgnoreCase(kind, "powershell")) return configuredLocalShellCommandForShell(current_shell);
    if (std.ascii.eqlIgnoreCase(kind, "pwsh")) return "pwsh.exe -NoLogo -NoProfile";
    if (std.ascii.eqlIgnoreCase(kind, "cmd")) return "cmd.exe";
    if (std.ascii.eqlIgnoreCase(kind, "wsl")) return "wsl.exe ~";
    return error.InvalidTabKind;
}

fn appendAscii(buf: []u8, pos: *usize, text: []const u8) bool {
    if (pos.* + text.len > buf.len) return false;
    @memcpy(buf[pos.*..][0..text.len], text);
    pos.* += text.len;
    return true;
}

/// Append `arg` as one double-quoted Windows command-line argument.
fn appendCommandLineQuotedArg(buf: []u8, pos: *usize, arg: []const u8) bool {
    if (pos.* >= buf.len) return false;
    buf[pos.*] = '"';
    pos.* += 1;
    for (arg) |ch| {
        if (ch == '"') {
            if (!appendAscii(buf, pos, "\\\"")) return false;
        } else {
            if (pos.* >= buf.len) return false;
            buf[pos.*] = ch;
            pos.* += 1;
        }
    }
    if (pos.* >= buf.len) return false;
    buf[pos.*] = '"';
    pos.* += 1;
    return true;
}

threadlocal var g_wsl_available_cached: bool = false;
threadlocal var g_wsl_available_value: bool = false;

/// Whether WSL has at least one installed distribution.
///
/// Detected by reading the per-user `Lxss` registry key that WSL populates when
/// a distro is registered — NOT by spawning `wsl.exe`. On a machine that only
/// has the System32 `wsl.exe` stub (WSL feature not installed), running any
/// `wsl.exe` subcommand pops an interactive "press a key to install WSL" window
/// and blocks for up to 60s, which would freeze app startup. The registry probe
/// is silent, non-blocking, and spawns no process. Cached after the first call.
pub fn wslAvailable() bool {
    if (g_wsl_available_cached) return g_wsl_available_value;
    g_wsl_available_cached = true;
    g_wsl_available_value = probeWslInstalledDistro();
    return g_wsl_available_value;
}

const lxss_subkey = std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\CurrentVersion\\Lxss");

/// Default WSL distribution name (e.g. "Ubuntu") as UTF-8 in `out`, read from
/// the same per-user `Lxss` key as `wslAvailable()`: `DefaultDistribution` holds
/// the distro GUID, and `Lxss\{GUID}\DistributionName` its name. Replaces
/// spawning `wsl.exe --list`, which blocked the UI thread on the first WSL
/// guest-path conversion (first split / new tab from a WSL tab).
pub fn wslDefaultDistroName(out: []u8) ?[]const u8 {
    const advapi32 = winapi;
    var hkey: windows.HKEY = undefined;
    if (advapi32.RegOpenKeyExW(windows.HKEY_CURRENT_USER, lxss_subkey, 0, winapi.KEY_READ, &hkey) != 0) return null;
    defer _ = advapi32.RegCloseKey(hkey);

    var guid: [64:0]u16 = undefined;
    _ = readRegSz(hkey, std.unicode.utf8ToUtf16LeStringLiteral(""), std.unicode.utf8ToUtf16LeStringLiteral("DefaultDistribution"), &guid) orelse return null;
    var name: [64:0]u16 = undefined;
    const units = readRegSz(hkey, &guid, std.unicode.utf8ToUtf16LeStringLiteral("DistributionName"), &name) orelse return null;
    // One UTF-16 unit expands to at most 3 UTF-8 bytes; utf16LeToUtf8 does not bounds-check.
    if (units.len == 0 or units.len * 3 > out.len) return null;
    const n = std.unicode.utf16LeToUtf8(out, units) catch return null;
    return out[0..n];
}

/// REG_SZ value under `hkey\subkey` ("" = hkey itself), without its terminator.
/// Null when missing, not a string, or longer than `buf`.
fn readRegSz(hkey: windows.HKEY, subkey: [*:0]const u16, value: [*:0]const u16, buf: *[64:0]u16) ?[]const u16 {
    var size: windows.DWORD = @sizeOf([64:0]u16);
    if (winapi.RegGetValueW(hkey, subkey, value, winapi.RRF.RT_REG_SZ, null, buf, &size) != 0) return null;
    const units: usize = size / 2;
    return buf[0..units -| 1];
}

fn probeWslInstalledDistro() bool {
    const advapi32 = winapi;
    var hkey: windows.HKEY = undefined;
    if (advapi32.RegOpenKeyExW(windows.HKEY_CURRENT_USER, lxss_subkey, 0, winapi.KEY_READ, &hkey) != 0) {
        return false;
    }
    defer _ = advapi32.RegCloseKey(hkey);
    // `DefaultDistribution` (a distro GUID) exists only while at least one distro
    // is registered; WSL removes it once the last distro is unregistered. Passing
    // null data/size queries the value's mere existence.
    const value_name = std.unicode.utf8ToUtf16LeStringLiteral("DefaultDistribution");
    return advapi32.RegQueryValueExW(hkey, value_name, null, null, null, null) == 0;
}

pub fn wslInteractiveCommand(buf: []u8, cwd: ?[]const u8) ?[]const u8 {
    var pos: usize = 0;
    if (!appendAscii(buf, &pos, "wsl.exe")) return null;

    if (cwd) |path| {
        if (path.len > 0) {
            if (!appendAscii(buf, &pos, " --cd ")) return null;
            if (!appendCommandLineQuotedArg(buf, &pos, path)) return null;
            return buf[0..pos];
        }
    }

    if (!appendAscii(buf, &pos, " ~")) return null;
    return buf[0..pos];
}

pub fn wslShellCommand(buf: []u8, command: []const u8) ?[]const u8 {
    var pos: usize = 0;
    if (!appendAscii(buf, &pos, "wsl.exe --exec sh -lc ")) return null;
    if (!appendCommandLineQuotedArg(buf, &pos, command)) return null;
    return buf[0..pos];
}

pub fn wslExecArgv(command: []const u8) [5][]const u8 {
    return .{ "wsl.exe", "--exec", "sh", "-lc", command };
}

pub fn localShellInitialCommand(buf: []u8, current_shell: CommandLine, command: []const u8) ?[]const u8 {
    if (!shellCommandLooksLikeConfiguredLocalShell(current_shell)) return null;
    var pos: usize = 0;
    if (!appendAscii(buf, &pos, configuredLocalShellCommandForShell(current_shell))) return null;
    if (!appendAscii(buf, &pos, " -NoLogo -NoExit -Command ")) return null;
    if (!appendCommandLineQuotedArg(buf, &pos, command)) return null;
    return buf[0..pos];
}

pub fn sshLauncherDetail() []const u8 {
    return "ssh.exe";
}

pub fn wslLauncherDetail() []const u8 {
    return "wsl.exe ~";
}

pub fn sshExecutableName() []const u8 {
    return "ssh.exe";
}

pub fn scpExecutableName() []const u8 {
    return "scp.exe";
}

pub fn sshInteractiveCommand(buf: []u8, options: SshCommandOptions) ?[]const u8 {
    var pos: usize = 0;
    // `/c` (run then terminate), not `/k` (keep open): when ssh exits the cmd
    // host exits too, so the panel's process actually ends. That lets the
    // exited-panel reconnect flow fire ("Press Enter to reconnect") instead of
    // dropping the user into a lingering local cmd prompt. The cmd wrapper is
    // kept (vs bare ssh.exe) so the remote-command quoting below is unchanged.
    if (!appendAscii(buf, &pos, "cmd.exe /c ssh.exe -tt ")) return null;
    if (!appendSshOptionString(buf, &pos, options, .interactive)) return null;
    if (options.port.len > 0) {
        if (!appendAscii(buf, &pos, "-p ")) return null;
        if (!appendAscii(buf, &pos, options.port)) return null;
        if (!appendAscii(buf, &pos, " ")) return null;
    }
    if (!appendAscii(buf, &pos, options.user)) return null;
    if (!appendAscii(buf, &pos, "@")) return null;
    if (!appendAscii(buf, &pos, options.host)) return null;
    if (options.remote_command.len > 0) {
        // Preserve the caller's command byte-for-byte. In particular, do not
        // forge TERM_PROGRAM: remote TUIs use it as a capability promise and
        // may enter terminal-specific protocols WispTerm does not implement.
        if (!appendAscii(buf, &pos, " ")) return null;
        if (!appendCommandLineQuotedArg(buf, &pos, options.remote_command)) return null;
    }
    return buf[0..pos];
}

pub fn sshControlCommand(buf: []u8, options: SshCommandOptions) ?[]const u8 {
    var pos: usize = 0;
    // Hidden controller transport: launch ssh.exe directly so process exit
    // means the transport is really gone. Interactive SSH tabs wrap in
    // `cmd.exe /c` (above) — also exits on ssh close, but via cmd so the
    // remote-command quoting matches the interactive path.
    if (!appendAscii(buf, &pos, "ssh.exe -tt ")) return null;
    if (!appendSshOptionString(buf, &pos, options, .control)) return null;
    if (options.port.len > 0) {
        if (!appendAscii(buf, &pos, "-p ")) return null;
        if (!appendAscii(buf, &pos, options.port)) return null;
        if (!appendAscii(buf, &pos, " ")) return null;
    }
    if (!appendAscii(buf, &pos, options.user)) return null;
    if (!appendAscii(buf, &pos, "@")) return null;
    if (!appendAscii(buf, &pos, options.host)) return null;
    if (options.remote_command.len > 0) {
        if (!appendAscii(buf, &pos, " ")) return null;
        if (!appendCommandLineQuotedArg(buf, &pos, options.remote_command)) return null;
    }
    return buf[0..pos];
}

const SshInvocationMode = enum { interactive, control };

fn effectiveSshAuthMethod(options: SshCommandOptions) ssh_connection.SshAuthMethod {
    if (options.password_auth) return .password;
    return options.auth_method;
}

fn appendSshOptionString(buf: []u8, pos: *usize, options: SshCommandOptions, mode: SshInvocationMode) bool {
    // ServerAlive*: 30s probes keep NAT/firewall state alive; CountMax=20 gives
    // a 10-minute tolerance window so lossy links (e.g. cross-border routes) are
    // ridden out by TCP retransmission instead of OpenSSH hard-killing the
    // session after 3 missed probes. Keep both platforms' builders in sync.
    if (!appendAscii(buf, pos, "-o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ServerAliveCountMax=20 ")) return false;
    if (options.terminal_capabilities) {
        if (!appendAscii(buf, pos, "-o SetEnv=TERM_PROGRAM=ghostty -o SetEnv=COLORTERM=truecolor ")) return false;
    }
    if (!options.network_proxy.allowsJump(options.proxy_jump)) return false;
    if (options.network_proxy.kind != .none) {
        if (!appendAscii(buf, pos, "-o ")) return false;
        if (!appendCommandLineQuotedArg(buf, pos, options.network_proxy.option())) return false;
        if (!appendAscii(buf, pos, " -o ConnectTimeout=10 ")) return false;
    }
    const auth_method = effectiveSshAuthMethod(options);
    switch (auth_method) {
        .password => {
            if (!appendAscii(buf, pos, "-o PreferredAuthentications=password,keyboard-interactive -o PubkeyAuthentication=no ")) return false;
            if (mode == .control and !appendAscii(buf, pos, "-o NumberOfPasswordPrompts=1 ")) return false;
        },
        .key, .credentials => {
            if (mode == .control and !appendAscii(buf, pos, "-o BatchMode=yes ")) return false;
        },
    }
    if (options.legacy_algorithms) {
        if (!appendAscii(buf, pos, "-o HostkeyAlgorithms=+ssh-rsa,ssh-dss -o PubkeyAcceptedAlgorithms=+ssh-rsa,ssh-dss -o KexAlgorithms=+diffie-hellman-group14-sha1,diffie-hellman-group1-sha1 -o Ciphers=+aes128-cbc,3des-cbc ")) return false;
    }
    if (options.proxy_jump.len > 0) {
        if (!appendAscii(buf, pos, "-o ProxyJump=")) return false;
        if (!appendAscii(buf, pos, options.proxy_jump)) return false;
        if (!appendAscii(buf, pos, " ")) return false;
    }
    if (auth_method == .key and options.identity_file.len > 0) {
        if (!appendAscii(buf, pos, "-i ")) return false;
        if (!appendCommandLineQuotedArg(buf, pos, options.identity_file)) return false;
        if (!appendAscii(buf, pos, " ")) return false;
    }
    return true;
}

pub fn launchKindForCommand(command: CommandLine) LaunchKind {
    var buf: [512]u8 = undefined;
    const lower = commandLineLowerAscii(command, &buf);

    if (std.mem.indexOf(u8, lower, "ssh.exe") != null or
        std.mem.startsWith(u8, lower, "ssh "))
    {
        return .ssh;
    }
    if (std.mem.indexOf(u8, lower, "wsl.exe") != null or
        std.mem.startsWith(u8, lower, "wsl "))
    {
        return .wsl;
    }
    return .local;
}

fn wslenvContainsEntry(wslenv: []const u8, entry: []const u8) bool {
    var it = std.mem.splitScalar(u8, wslenv, ':');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, entry)) return true;
    }
    return false;
}

fn countWslenvEntry(wslenv: []const u8, entry: []const u8) usize {
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, wslenv, ':');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, entry)) count += 1;
    }
    return count;
}

fn appendWslenvEntry(allocator: std.mem.Allocator, env: *std.process.Environ.Map, entry: []const u8) !void {
    const key = "WSLENV";
    if (env.get(key)) |current| {
        if (wslenvContainsEntry(current, entry)) return;
        const merged = if (current.len == 0)
            try allocator.dupe(u8, entry)
        else
            try allocator.print("{s}:{s}", .{ current, entry });
        defer allocator.free(merged);
        try env.put(key, merged);
        return;
    }

    try env.put(key, entry);
}

fn applyNativeTerminalEnvironment(env: *std.process.Environ.Map) !void {
    // WispTerm embeds Ghostty's VT and Kitty graphics renderer. Advertise the
    // terminal identity so TUIs such as Pi select Kitty image output instead
    // of conservatively disabling images on native Windows consoles.
    try env.put("COLORTERM", "truecolor");
    try env.put("TERM_PROGRAM", "ghostty");
}

fn applyWslTerminalEnvironment(allocator: std.mem.Allocator, env: *std.process.Environ.Map) !void {
    try env.put("TERM", "xterm-256color");
    try applyNativeTerminalEnvironment(env);
    // Advertise as Ghostty (our embedded VT engine) so TUIs that gate the Kitty
    // keyboard protocol on a TERM_PROGRAM allowlist (Claude Code, …) enable it
    // and Shift+Enter becomes a distinct CSI-u sequence. See pty_posix.zig and
    // issue #302.

    try appendWslenvEntry(allocator, env, "TERM/u");
    try appendWslenvEntry(allocator, env, "COLORTERM/u");
    try appendWslenvEntry(allocator, env, "TERM_PROGRAM/u");
}

fn allocTerminalEnvironmentBlock(
    allocator: std.mem.Allocator,
    command: CommandLine,
    env_map_out: *?std.process.Environ.Map,
    advertise_terminal_capabilities: bool,
    pane: ?@import("pty_command.zig").PaneIdentity,
) !?[:0]const u16 {
    const launch_kind = launchKindForCommand(command);
    const user_env = shell_env.entries();
    if (launch_kind == .ssh and !advertise_terminal_capabilities and user_env.len == 0 and
        !app_io.environ().containsConstant("WISPTERM_SURFACE_ID") and !app_io.environ().containsConstant("WISPTERM_LAUNCH_ID")) return null;

    var env = try app_io.environ().createMap(allocator);
    errdefer env.deinit();
    if (launch_kind != .ssh or advertise_terminal_capabilities) {
        switch (launch_kind) {
            .local, .ssh => try applyNativeTerminalEnvironment(&env),
            .wsl => try applyWslTerminalEnvironment(allocator, &env),
        }
    }
    // User `env = KEY=VALUE` config last, so it overrides the values above
    // (Ghostty applies `config.env` the same way in termio/Exec.zig).
    for (user_env) |entry| try env.put(entry.key, entry.value);
    if (pane) |identity| {
        try env.put("WISPTERM_SURFACE_ID", &identity.id);
        try env.put("WISPTERM_LAUNCH_ID", &identity.launch);
    } else {
        _ = env.swapRemove("WISPTERM_SURFACE_ID");
        _ = env.swapRemove("WISPTERM_LAUNCH_ID");
    }

    const env_block = (try env.createWindowsBlock(allocator, .{})).slice;
    env_map_out.* = env;
    return env_block;
}

// PowerShell's Set-Location changes the runspace, not the Win32 process cwd.
// Report its real filesystem location via Windows Terminal's OSC 9;9. PowerShell
// 7 exposes a location event, so the user's prompt (including oh-my-posh) and
// any existing event handler can keep running as configured. Windows PowerShell
// 5.1 has no such event; call the original prompt before emitting the report.
const report_location =
    "if ($PWD.Provider.Name -eq 'FileSystem') { [Console]::Write([char]27+']9;9;'+$PWD.ProviderPath+[char]7) }";
const powershell_integration =
    " -Command \"" ++
    "if ($PSVersionTable.PSVersion.Major -ge 7) { & { " ++
    "$report = { " ++ report_location ++ " }; " ++
    "$ic = $ExecutionContext.SessionState.InvokeCommand; " ++
    "$ic.LocationChangedAction = [Delegate]::Combine($ic.LocationChangedAction, " ++
    "[System.EventHandler[System.Management.Automation.LocationChangedEventArgs]]$report); & $report " ++
    "} } else { $global:__WispTermPrompt = $function:prompt; " ++
    "function global:prompt { $result = & $global:__WispTermPrompt; " ++ report_location ++ "; $result } }\"";

/// Only augment plain interactive PowerShell launches. In particular never
/// append script text to -Command, -File, encoded commands, or arbitrary args.
fn shellIntegrationSuffix(command: CommandLine) ![]const u16 {
    var args = try std.process.Args.Iterator.Windows.init(std.heap.page_allocator, command);
    defer args.deinit();
    const exe = std.fs.path.basenameWindows(args.next() orelse return &.{});
    if (!std.ascii.eqlIgnoreCase(exe, "pwsh.exe") and !std.ascii.eqlIgnoreCase(exe, "pwsh") and
        !std.ascii.eqlIgnoreCase(exe, "powershell.exe") and !std.ascii.eqlIgnoreCase(exe, "powershell")) return &.{};
    var no_exit = false;
    while (args.next()) |arg| {
        if (std.ascii.eqlIgnoreCase(arg, "-NoExit")) {
            no_exit = true;
        } else if (!std.ascii.eqlIgnoreCase(arg, "-NoLogo") and !std.ascii.eqlIgnoreCase(arg, "-NoProfile")) {
            return &.{};
        }
    }
    const prefix = " -NoExit";
    const suffix = comptime blk: {
        @setEvalBranchQuota(20_000);
        break :blk std.unicode.utf8ToUtf16LeStringLiteral(prefix ++ powershell_integration);
    };
    return if (no_exit) suffix[prefix.len..] else suffix;
}

pub const Command = struct {
    pub const Exit = union(enum) {
        exited: u32,
        unknown,
    };

    pane: ?@import("pty_command.zig").PaneIdentity = null,

    process: HANDLE = INVALID_HANDLE_VALUE,
    thread: HANDLE = INVALID_HANDLE_VALUE,

    fn start(self: *Command, pseudo_console: PseudoConsoleHandle, command: CommandLine, cwd: Cwd, advertise_terminal_capabilities: bool, job: ?*const HANDLE) !void {
        // Query required attribute list size.
        const attr_count: DWORD = if (job != null) 2 else 1;
        var attr_size: usize = 0;
        _ = InitializeProcThreadAttributeList(null, attr_count, 0, &attr_size);

        const attr_list_mem = try std.heap.page_allocator.alloc(u8, attr_size);
        defer std.heap.page_allocator.free(attr_list_mem);

        const attr_list: ?*anyopaque = attr_list_mem.ptr;

        if (InitializeProcThreadAttributeList(attr_list, attr_count, 0, &attr_size) == 0) {
            return error.InitializeAttributeListFailed;
        }
        defer DeleteProcThreadAttributeList(attr_list);

        if (UpdateProcThreadAttribute(
            attr_list,
            0,
            proc_thread_attribute_pseudoconsole,
            pseudo_console,
            @sizeOf(PseudoConsoleHandle),
            null,
            null,
        ) == 0) {
            return error.UpdateAttributeFailed;
        }
        if (job) |handle| {
            // Assign at creation so the System32 launcher cannot spawn the
            // installed WSL client before joining the session's job.
            if (UpdateProcThreadAttribute(
                attr_list,
                0,
                proc_thread_attribute_job_list,
                @ptrCast(handle),
                @sizeOf(HANDLE),
                null,
                null,
            ) == 0) return error.UpdateJobAttributeFailed;
        }

        var startup_info = STARTUPINFOEXW{
            .StartupInfo = std.mem.zeroes(windows.STARTUPINFOW),
            .lpAttributeList = attr_list,
        };
        startup_info.StartupInfo.cb = @sizeOf(STARTUPINFOEXW);

        // Keep the configured command unchanged for environment selection and
        // reconnect. CreateProcessW gets its own mutable, terminated copy.
        const suffix = try shellIntegrationSuffix(command);
        const cmd_buf = try std.mem.concatWithSentinel(std.heap.page_allocator, u16, &.{ command, suffix }, 0);
        defer std.heap.page_allocator.free(cmd_buf);

        var env_map: ?std.process.Environ.Map = null;
        defer if (env_map) |*map| map.deinit();

        const env_block = try allocTerminalEnvironmentBlock(std.heap.page_allocator, command, &env_map, advertise_terminal_capabilities, self.pane);
        defer if (env_block) |block| std.heap.page_allocator.free(block);

        const creation_flags: DWORD = extended_startupinfo_present |
            (if (env_block != null) create_unicode_environment else 0);

        var proc_info: winapi.PROCESS_INFORMATION = undefined;
        if (CreateProcessW(
            null,
            @ptrCast(cmd_buf.ptr),
            null,
            null,
            0,
            creation_flags,
            if (env_block) |block| @ptrCast(@constCast(block.ptr)) else null,
            cwd,
            &startup_info,
            &proc_info,
        ) == 0) {
            return error.CreateProcessFailed;
        }

        self.process = proc_info.hProcess;
        self.thread = proc_info.hThread;
    }

    pub fn wait(self: *Command, block: bool) !?Exit {
        if (self.process == INVALID_HANDLE_VALUE) return null;

        const timeout: DWORD = if (block) infinite else 0;
        const result = WaitForSingleObject(self.process, timeout);

        if (result == wait_timeout) return null;
        if (result != wait_object_0) return error.WaitFailed;

        var exit_code: DWORD = 0;
        if (GetExitCodeProcess(self.process, &exit_code) == 0) return error.GetExitCodeFailed;

        return Exit{ .exited = exit_code };
    }

    pub fn waitUntilReaped(self: *Command, timeout_ms: u64) ?Exit {
        if (self.process == INVALID_HANDLE_VALUE) return null;
        const start_ms = app_io.milliTimestamp();
        while (true) {
            const result = self.wait(false) catch return null;
            if (result) |exit| return exit;
            if (self.process == INVALID_HANDLE_VALUE) return null;
            if (app_io.milliTimestamp() - start_ms >= @as(i64, @intCast(timeout_ms))) return null;
            app_io.sleep(5 * std.time.ns_per_ms);
        }
    }

    pub fn deinit(self: *Command) void {
        if (self.process != INVALID_HANDLE_VALUE) {
            windows.CloseHandle(self.process);
            self.process = INVALID_HANDLE_VALUE;
        }
        if (self.thread != INVALID_HANDLE_VALUE) {
            windows.CloseHandle(self.thread);
            self.thread = INVALID_HANDLE_VALUE;
        }
    }

    /// Best-effort termination. No graceful-shutdown signal equivalent to
    /// POSIX SIGHUP exists for console processes here, so this hard-kills.
    pub fn kill(self: *Command) void {
        if (self.process == INVALID_HANDLE_VALUE) return;
        _ = winapi.TerminateProcess(self.process, 1);
    }

    /// No POSIX-style pid cwd query on Windows (local preview uses shell reports).
    pub fn cwdQueryId(self: *const Command) ?i32 {
        _ = self;
        return null;
    }
};

pub fn startInPseudoConsole(command: *Command, pseudo_console: PseudoConsoleHandle, command_line: CommandLine, cwd: Cwd, advertise_terminal_capabilities: bool, job: ?*const HANDLE) !void {
    return command.start(pseudo_console, command_line, cwd, advertise_terminal_capabilities, job);
}

/// Match the executable only: a local command may mention wsl.exe in its arguments.
pub fn isWslClient(command_line: CommandLine) !bool {
    var args = try std.process.Args.Iterator.Windows.init(std.heap.page_allocator, command_line);
    defer args.deinit();
    const executable = args.next() orelse return false;
    const name = std.fs.path.basenameWindows(executable);
    return std.ascii.eqlIgnoreCase(name, "wsl") or std.ascii.eqlIgnoreCase(name, "wsl.exe") or
        std.ascii.eqlIgnoreCase(name, "wslg") or std.ascii.eqlIgnoreCase(name, "wslg.exe");
}

pub fn cwdToUtf8(out: []u8, cwd: Cwd) ?[]u8 {
    const ptr = cwd orelse return null;
    var len: usize = 0;
    while (ptr[len] != 0) : (len += 1) {}
    const utf8_len = std.unicode.utf16LeToUtf8(out, ptr[0..len]) catch return null;
    return out[0..utf8_len];
}

pub fn friendlyShellTitle(title: []const u8) []const u8 {
    var lower_buf: [512]u8 = undefined;
    const len = @min(title.len, lower_buf.len);
    for (0..len) |i| {
        lower_buf[i] = if (title[i] >= 'A' and title[i] <= 'Z') title[i] + 32 else title[i];
    }
    const lower = lower_buf[0..len];

    if (std.mem.indexOf(u8, lower, "powershell.exe") != null) return "Windows PowerShell";
    if (std.mem.indexOf(u8, lower, "pwsh.exe") != null) return "PowerShell";
    if (std.mem.indexOf(u8, lower, "powershell") != null and
        std.mem.indexOf(u8, lower, ".exe") == null) return "Windows PowerShell";
    if (std.mem.indexOf(u8, lower, "pwsh") != null and
        std.mem.indexOf(u8, lower, ".exe") == null) return "PowerShell";
    if (std.mem.indexOf(u8, lower, "cmd.exe") != null) return "Command Prompt";
    if (std.mem.eql(u8, lower, "cmd")) return "Command Prompt";
    if (std.mem.indexOf(u8, lower, "wsl.exe") != null) return "WSL";
    if (std.mem.eql(u8, lower, "wsl")) return "WSL";

    return title;
}

test "Windows cwd integration is limited to interactive PowerShell launches" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "pwsh.exe", "powershell", "PWSH -NoLogo -NoProfile", "\"C:\\Program Files\\PowerShell\\7\\pwsh.exe\" -nologo" }) |line| {
        const cmd = try allocCommandLineFromUtf8(allocator, line);
        defer freeCommandLine(allocator, cmd);
        const suffix = try shellIntegrationSuffix(cmd);
        try std.testing.expect(std.mem.startsWith(u16, suffix, wide(" -NoExit -Command ")));
        try std.testing.expect(std.mem.indexOf(u16, suffix, wide("]9;9;")) != null);
    }
    try std.testing.expect(std.mem.startsWith(u16, try shellIntegrationSuffix(wide("pwsh -NoExit")), wide(" -Command ")));
    for ([_][]const u8{
        "cmd.exe",
        "wsl.exe ~",
        "ssh.exe host",
        "notpwsh.exe",
        "cmd.exe /c pwsh.exe",
        "pwsh -File job.ps1",
        "powershell -NonInteractive",
        "pwsh -EncodedCommand abc",
        "pwsh -NoExit -Command echo test",
        "pwsh.exe script.ps1",
        "pwsh.exe -c cd",
    }) |line| {
        const cmd = try allocCommandLineFromUtf8(allocator, line);
        defer freeCommandLine(allocator, cmd);
        try std.testing.expectEqual(@as(usize, 0), (try shellIntegrationSuffix(cmd)).len);
    }
}

test "WSL client cleanup matches the launched executable only" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    try std.testing.expect(try isWslClient(wide("wsl ~")));
    try std.testing.expect(try isWslClient(wide("\"C:\\Program Files\\WSL\\WSL.EXE\" --cd ~")));
    try std.testing.expect(try isWslClient(wide("wslg.exe --exec xterm")));
    try std.testing.expect(!try isWslClient(wide("cmd.exe /k echo wsl.exe")));
    try std.testing.expect(!try isWslClient(wide("notwsl.exe")));
}

test "windows pty command maps native shell titles to friendly display labels" {
    try std.testing.expectEqualStrings("Windows PowerShell", friendlyShellTitle("C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"));
    try std.testing.expectEqualStrings("PowerShell", friendlyShellTitle("pwsh"));
    try std.testing.expectEqualStrings("Command Prompt", friendlyShellTitle("cmd.exe"));
    try std.testing.expectEqualStrings("WSL", friendlyShellTitle("wsl.exe"));
    try std.testing.expectEqualStrings("nvim", friendlyShellTitle("nvim"));
}

test "windows pty command classifies launch context from native command lines" {
    const allocator = std.testing.allocator;

    const ssh = try allocCommandLineFromUtf8(allocator, "cmd.exe /c ssh.exe -tt user@example.test");
    defer freeCommandLine(allocator, ssh);
    try std.testing.expectEqual(LaunchKind.ssh, launchKindForCommand(commandLineFromOwned(ssh)));

    const wsl = try allocCommandLineFromUtf8(allocator, "wsl.exe ~");
    defer freeCommandLine(allocator, wsl);
    try std.testing.expectEqual(LaunchKind.wsl, launchKindForCommand(commandLineFromOwned(wsl)));

    const local = try allocCommandLineFromUtf8(allocator, "powershell.exe -NoLogo");
    defer freeCommandLine(allocator, local);
    try std.testing.expectEqual(LaunchKind.local, launchKindForCommand(commandLineFromOwned(local)));
}

test "windows pty command maps tab kinds to command lines" {
    const current_shell_owned = try allocCommandLineFromUtf8(std.testing.allocator, "pwsh.exe");
    defer freeCommandLine(std.testing.allocator, current_shell_owned);
    const current_shell = commandLineFromOwned(current_shell_owned);

    try std.testing.expectEqualStrings("pwsh.exe", try tabCommandForKind("powershell", current_shell));
    try std.testing.expectEqualStrings("pwsh.exe -NoLogo -NoProfile", try tabCommandForKind("pwsh", current_shell));
    try std.testing.expectEqualStrings("cmd.exe", try tabCommandForKind("cmd", current_shell));
    try std.testing.expectEqualStrings("wsl.exe ~", try tabCommandForKind("wsl", current_shell));
}

test "windows pty command builds WSL interactive command lines" {
    var buf: [1024]u8 = undefined;

    try std.testing.expectEqualStrings("wsl.exe ~", wslInteractiveCommand(&buf, null).?);
    try std.testing.expectEqualStrings("wsl.exe --cd \"~/work dir\"", wslInteractiveCommand(&buf, "~/work dir").?);
    try std.testing.expectEqualStrings("wsl.exe --cd \"~/a\\\"b\"", wslInteractiveCommand(&buf, "~/a\"b").?);
}

test "windows pty command builds SSH interactive command lines" {
    var buf: [1024]u8 = undefined;

    try std.testing.expectEqualStrings(
        "cmd.exe /c ssh.exe -tt -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ServerAliveCountMax=20 -p 2222 user@example.test",
        sshInteractiveCommand(&buf, .{
            .user = "user",
            .host = "example.test",
            .port = "2222",
            .password_auth = false,
            .legacy_algorithms = false,
        }).?,
    );

    try std.testing.expectEqualStrings(
        "cmd.exe /c ssh.exe -tt -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ServerAliveCountMax=20 -o PreferredAuthentications=password,keyboard-interactive -o PubkeyAuthentication=no -o HostkeyAlgorithms=+ssh-rsa,ssh-dss -o PubkeyAcceptedAlgorithms=+ssh-rsa,ssh-dss -o KexAlgorithms=+diffie-hellman-group14-sha1,diffie-hellman-group1-sha1 -o Ciphers=+aes128-cbc,3des-cbc user@example.test",
        sshInteractiveCommand(&buf, .{
            .user = "user",
            .host = "example.test",
            .port = "",
            .password_auth = true,
            .legacy_algorithms = true,
        }).?,
    );

    // ProxyJump is inserted after the auth/legacy flags, before any port flag.
    try std.testing.expectEqualStrings(
        "cmd.exe /c ssh.exe -tt -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ServerAliveCountMax=20 -o ProxyJump=admin@jump.test:2200 -p 2222 user@example.test",
        sshInteractiveCommand(&buf, .{
            .user = "user",
            .host = "example.test",
            .port = "2222",
            .proxy_jump = "admin@jump.test:2200",
        }).?,
    );

    try std.testing.expectEqualStrings(
        "cmd.exe /c ssh.exe -tt -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ServerAliveCountMax=20 -i \"C:/Users/user/.ssh/id_ed25519\" user@example.test",
        sshInteractiveCommand(&buf, .{
            .user = "user",
            .host = "example.test",
            .auth_method = .key,
            .identity_file = "C:/Users/user/.ssh/id_ed25519",
        }).?,
    );

    try std.testing.expectEqualStrings(
        "cmd.exe /c ssh.exe -tt -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ServerAliveCountMax=20 user@example.test \"cd /srv && claude\"",
        sshInteractiveCommand(&buf, .{
            .user = "user",
            .host = "example.test",
            .remote_command = "cd /srv && claude",
        }).?,
    );
}

test "windows pty command builds direct SSH control command lines" {
    var buf: [1024]u8 = undefined;

    try std.testing.expectEqualStrings(
        "ssh.exe -tt -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ServerAliveCountMax=20 -o BatchMode=yes -p 2222 user@example.test \"tmux -CC new -A -s wispterm-test\"",
        sshControlCommand(&buf, .{
            .user = "user",
            .host = "example.test",
            .port = "2222",
            .remote_command = "tmux -CC new -A -s wispterm-test",
        }).?,
    );

    try std.testing.expectEqualStrings(
        "ssh.exe -tt -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ServerAliveCountMax=20 -o PreferredAuthentications=password,keyboard-interactive -o PubkeyAuthentication=no -o NumberOfPasswordPrompts=1 user@example.test \"tmux -CC new -A -s wispterm-test\"",
        sshControlCommand(&buf, .{
            .user = "user",
            .host = "example.test",
            .password_auth = true,
            .remote_command = "tmux -CC new -A -s wispterm-test",
        }).?,
    );

    try std.testing.expectEqualStrings(
        "ssh.exe -tt -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ServerAliveCountMax=20 -o BatchMode=yes -i \"C:/Users/user/.ssh/id_ed25519\" user@example.test \"tmux -CC new -A -s wispterm-test\"",
        sshControlCommand(&buf, .{
            .user = "user",
            .host = "example.test",
            .auth_method = .key,
            .identity_file = "C:/Users/user/.ssh/id_ed25519",
            .remote_command = "tmux -CC new -A -s wispterm-test",
        }).?,
    );
}

test "windows pty command builds WSL exec argv for helper processes" {
    const argv = wslExecArgv("printf %s \"$HOME\"");
    try std.testing.expectEqual(@as(usize, 5), argv.len);
    try std.testing.expectEqualStrings("wsl.exe", argv[0]);
    try std.testing.expectEqualStrings("--exec", argv[1]);
    try std.testing.expectEqualStrings("sh", argv[2]);
    try std.testing.expectEqualStrings("-lc", argv[3]);
    try std.testing.expectEqualStrings("printf %s \"$HOME\"", argv[4]);
}

test "windows pty command advertises native terminal capabilities" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();

    try applyNativeTerminalEnvironment(&env);

    try std.testing.expectEqualStrings("truecolor", env.get("COLORTERM").?);
    try std.testing.expectEqualStrings("ghostty", env.get("TERM_PROGRAM").?);
    try std.testing.expect(env.get("TERM") == null);
}

test "windows pty command leaves SSH environment untouched" {
    const allocator = std.testing.allocator;
    const ssh = try allocCommandLineFromUtf8(allocator, "cmd.exe /c ssh.exe -tt user@example.test");
    defer freeCommandLine(allocator, ssh);

    var env_map: ?std.process.Environ.Map = null;
    const env_block = try allocTerminalEnvironmentBlock(allocator, commandLineFromOwned(ssh), &env_map, false, null);
    defer if (env_block) |block| allocator.free(block);
    defer if (env_map) |*map| map.deinit();
    if (app_io.environ().containsConstant("WISPTERM_SURFACE_ID") or app_io.environ().containsConstant("WISPTERM_LAUNCH_ID")) {
        try std.testing.expect(!env_map.?.contains("WISPTERM_SURFACE_ID"));
        try std.testing.expect(!env_map.?.contains("WISPTERM_LAUNCH_ID"));
    } else {
        try std.testing.expect(env_block == null);
        try std.testing.expect(env_map == null);
    }
}

test "windows pty command opts into SSH terminal environment" {
    const allocator = std.testing.allocator;
    const ssh = try allocCommandLineFromUtf8(allocator, "cmd.exe /c ssh.exe -tt user@example.test");
    defer freeCommandLine(allocator, ssh);

    var env_map: ?std.process.Environ.Map = null;
    const env_block = try allocTerminalEnvironmentBlock(allocator, commandLineFromOwned(ssh), &env_map, true, null);
    defer if (env_block) |block| allocator.free(block);
    defer if (env_map) |*map| map.deinit();

    try std.testing.expect(env_block != null);
    try std.testing.expectEqualStrings("truecolor", env_map.?.get("COLORTERM").?);
    try std.testing.expectEqualStrings("ghostty", env_map.?.get("TERM_PROGRAM").?);
}

test "windows pty command applies user env config over terminal defaults" {
    const allocator = std.testing.allocator;
    var map: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    defer map.deinit(allocator);
    try map.put(allocator, "MSYSTEM", "CLANG64");
    try map.put(allocator, "TERM_PROGRAM", "custom");
    try shell_env.set(allocator, &map);
    defer shell_env.clear();

    const local = try allocCommandLineFromUtf8(allocator, "cmd.exe");
    defer freeCommandLine(allocator, local);
    var env_map: ?std.process.Environ.Map = null;
    const pane = @import("pty_command.zig").PaneIdentity.init("00000000000000af".*);
    const env_block = try allocTerminalEnvironmentBlock(allocator, commandLineFromOwned(local), &env_map, false, pane);
    defer if (env_block) |block| allocator.free(block);
    defer if (env_map) |*m| m.deinit();
    try std.testing.expectEqualStrings("CLANG64", env_map.?.get("MSYSTEM").?);
    try std.testing.expectEqualStrings(&pane.id, env_map.?.get("WISPTERM_SURFACE_ID").?);
    try std.testing.expectEqualStrings(&pane.launch, env_map.?.get("WISPTERM_LAUNCH_ID").?);
    try std.testing.expectEqualStrings("custom", env_map.?.get("TERM_PROGRAM").?);

    // SSH without capability advertising still receives the user env (the
    // inherited COLORTERM/TERM_PROGRAM are not asserted: the test process may
    // itself run inside a terminal that sets them).
    const ssh = try allocCommandLineFromUtf8(allocator, "cmd.exe /c ssh.exe -tt user@example.test");
    defer freeCommandLine(allocator, ssh);
    var ssh_env: ?std.process.Environ.Map = null;
    const ssh_block = try allocTerminalEnvironmentBlock(allocator, commandLineFromOwned(ssh), &ssh_env, false, null);
    defer if (ssh_block) |block| allocator.free(block);
    defer if (ssh_env) |*m| m.deinit();
    try std.testing.expect(ssh_block != null);
    try std.testing.expectEqualStrings("CLANG64", ssh_env.?.get("MSYSTEM").?);
}

test "windows pty command applies WSL terminal environment bridge" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();

    try env.put("WSLENV", "EXISTING/u:TERM_PROGRAM/u");
    try applyWslTerminalEnvironment(std.testing.allocator, &env);

    try std.testing.expectEqualStrings("xterm-256color", env.get("TERM").?);
    try std.testing.expectEqualStrings("truecolor", env.get("COLORTERM").?);
    try std.testing.expectEqualStrings("ghostty", env.get("TERM_PROGRAM").?);

    const wslenv = env.get("WSLENV").?;
    try std.testing.expect(wslenvContainsEntry(wslenv, "EXISTING/u"));
    try std.testing.expect(wslenvContainsEntry(wslenv, "TERM/u"));
    try std.testing.expect(wslenvContainsEntry(wslenv, "COLORTERM/u"));
    try std.testing.expect(wslenvContainsEntry(wslenv, "TERM_PROGRAM/u"));
    try std.testing.expectEqual(@as(usize, 1), countWslenvEntry(wslenv, "TERM_PROGRAM/u"));
}

test "windows pty command exposes session launcher command details" {
    try std.testing.expectEqualStrings("ssh.exe", sshLauncherDetail());
    try std.testing.expectEqualStrings("wsl.exe ~", wslLauncherDetail());
    try std.testing.expectEqualStrings("ssh.exe", sshExecutableName());
    try std.testing.expectEqualStrings("scp.exe", scpExecutableName());
}

test "Windows session proxy option is quoted and cannot silently coexist with jump" {
    const route = ssh_connection.network_proxy.Config.forHelper(.socks5, "127.0.0.1", "7897", "C:/Program Files/WispTerm/wispterm-ssh-proxy.exe").?;
    var buf: [4096]u8 = undefined;
    const cmd = sshInteractiveCommand(&buf, .{ .user = "alice", .host = "host.test", .network_proxy = route }).?;
    try std.testing.expect(std.mem.indexOf(u8, cmd, "ProxyCommand=") != null);
    try std.testing.expect(std.mem.indexOf(u8, cmd, "socks5 127.0.0.1 7897 %h %p") != null);
    try std.testing.expect(sshInteractiveCommand(&buf, .{ .user = "alice", .host = "host.test", .network_proxy = route, .proxy_jump = "bastion" }) == null);
}
