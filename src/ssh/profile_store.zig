const app_io = @import("../runtime.zig");
const std = @import("std");
const ssh_connection = @import("connection.zig");
const profile_codec = @import("../renderer/overlays/profile_codec.zig");
const platform_dirs = @import("../platform/dirs.zig");
const platform_atomic_file = @import("../platform/atomic_file.zig");
const command_palette_model = @import("../command/palette_model.zig");

pub const SSH_PROFILES_HEADER = "# WispTerm SSH profiles. Fields are hex encoded: name, host, user, password, port, proxy_jump, auth_method, identity_file, proxy_type, proxy_host, proxy_port.\n";

pub fn profilesPath(allocator: std.mem.Allocator) ![]const u8 {
    return platform_dirs.sshHostsPath(allocator);
}

pub fn loadProfiles(allocator: std.mem.Allocator, out: []profile_codec.SshProfile) usize {
    const path = profilesPath(allocator) catch return 0;
    defer allocator.free(path);
    const content = std.Io.Dir.cwd().readFileAlloc(app_io.io(), path, allocator, .limited(1024 * 1024)) catch return 0;
    defer allocator.free(content);
    return loadProfilesFromContent(content, out);
}

pub fn loadProfilesFromContent(content: []const u8, out: []profile_codec.SshProfile) usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line_raw| {
        if (count >= out.len) break;
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (line.len == 0 or line[0] == '#') continue;
        const profile = profile_codec.decodeSshProfileLine(line) orelse continue;
        out[count] = profile;
        count += 1;
    }
    return count;
}

pub fn saveProfiles(allocator: std.mem.Allocator, profiles: []const profile_codec.SshProfile) bool {
    return saveProfilesKeepingNew(allocator, profiles, null);
}

/// Save a cached list without dropping profiles that appeared on disk since it
/// was loaded (a sync or another window wrote them). `known` = hashes of every
/// name the cache has seen (`profile_codec.profileNameHash`); null overwrites.
pub fn saveProfilesKeepingNew(allocator: std.mem.Allocator, profiles: []const profile_codec.SshProfile, known: ?[]const u64) bool {
    const path = profilesPath(allocator) catch return false;
    defer allocator.free(path);
    if (std.fs.path.dirname(path)) |dir| {
        std.Io.Dir.cwd().createDirPath(app_io.io(), dir) catch return false;
    }

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    out.appendSlice(allocator, SSH_PROFILES_HEADER) catch return false;
    for (profiles) |*profile| {
        appendProfileLine(allocator, &out, profile) catch return false;
    }
    if (known) |seen| {
        const disk = std.Io.Dir.cwd().readFileAlloc(app_io.io(), path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => @as([]u8, &.{}),
            else => return false,
        };
        defer allocator.free(disk);
        const names = allocator.alloc([]const u8, profiles.len) catch return false;
        defer allocator.free(names);
        for (profiles, names) |*profile, *name| name.* = profile_codec.profileField(profile, .name);
        profile_codec.appendNewDiskLines(allocator, &out, disk, names, seen) catch return false;
    }
    platform_atomic_file.writeFileReplaceSafe(path, out.items) catch return false;
    return true;
}

pub fn appendProfileLine(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), profile: *const profile_codec.SshProfile) !void {
    for (0..profile_codec.SSH_FIELD_COUNT) |i| {
        if (i > 0) try out.append(allocator, '\t');
        try appendHexField(allocator, out, profile.fields[i][0..profile.lens[i]]);
    }
    try out.append(allocator, '\n');
}

fn appendHexField(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), value: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (value) |ch| {
        try out.append(allocator, hex[ch >> 4]);
        try out.append(allocator, hex[ch & 0x0f]);
    }
}

pub fn connectionByName(allocator: std.mem.Allocator, profile_name: []const u8, legacy_algorithms: bool) ?ssh_connection.SshConnection {
    const path = profilesPath(allocator) catch return null;
    defer allocator.free(path);
    const content = std.Io.Dir.cwd().readFileAlloc(app_io.io(), path, allocator, .limited(1024 * 1024)) catch return null;
    defer allocator.free(content);
    return findConnectionInContent(content, profile_name, legacy_algorithms);
}

pub fn findConnectionInContent(content: []const u8, profile_name: []const u8, legacy_algorithms: bool) ?ssh_connection.SshConnection {
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (line.len == 0 or line[0] == '#') continue;
        const profile = profile_codec.decodeSshProfileLine(line) orelse continue;
        if (!std.ascii.eqlIgnoreCase(profile_name, profile_codec.profileField(&profile, .name))) continue;
        return connectionFromProfile(&profile, legacy_algorithms);
    }
    return null;
}

/// Like `connectionByName`, but also matches a saved profile's host/IP when the
/// name does not hit. Name wins so two profiles that share a host stay distinct.
pub fn connectionByNameOrHost(allocator: std.mem.Allocator, key: []const u8, legacy_algorithms: bool) ?ssh_connection.SshConnection {
    const path = profilesPath(allocator) catch return null;
    defer allocator.free(path);
    const content = std.Io.Dir.cwd().readFileAlloc(app_io.io(), path, allocator, .limited(1024 * 1024)) catch return null;
    defer allocator.free(content);
    return findConnectionInContentByNameOrHost(content, key, legacy_algorithms);
}

pub fn findConnectionInContentByNameOrHost(content: []const u8, key: []const u8, legacy_algorithms: bool) ?ssh_connection.SshConnection {
    if (findConnectionInContent(content, key, legacy_algorithms)) |conn| return conn;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (line.len == 0 or line[0] == '#') continue;
        const profile = profile_codec.decodeSshProfileLine(line) orelse continue;
        if (!std.ascii.eqlIgnoreCase(key, profile_codec.profileField(&profile, .ip))) continue;
        return connectionFromProfile(&profile, legacy_algorithms);
    }
    return null;
}

pub fn connectionFromProfile(profile: *const profile_codec.SshProfile, legacy_algorithms: bool) ?ssh_connection.SshConnection {
    const host = profile_codec.profileField(profile, .ip);
    const user = profile_codec.profileField(profile, .user);
    const port = profile_codec.profileField(profile, .port);
    const password = profile_codec.profileField(profile, .password);
    const proxy_jump = profile_codec.profileField(profile, .proxy_jump);
    const auth_method = ssh_connection.SshAuthMethod.parse(profile_codec.profileField(profile, .auth_method)) orelse return null;
    const identity_file = profile_codec.profileField(profile, .identity_file);
    if (host.len == 0 or user.len == 0) return null;
    if (!isSshTokenSafe(host) or !isSshTokenSafe(user)) return null;
    if (port.len > 0 and !isPortTokenSafe(port)) return null;
    if (!command_palette_model.isProxyJumpSafe(proxy_jump)) return null;
    if (auth_method == .password and password.len == 0) return null;
    if (auth_method == .key and !isIdentityFileSafe(identity_file)) return null;

    var conn: ssh_connection.SshConnection = .{};
    conn.host_len = copyBounded(conn.host_buf[0..], host);
    conn.user_len = copyBounded(conn.user_buf[0..], user);
    conn.port_len = copyBounded(conn.port_buf[0..], port);
    conn.password_len = copyBounded(conn.password_buf[0..], password);
    conn.proxy_jump_len = copyBounded(conn.proxy_jump_buf[0..], proxy_jump);
    conn.identity_file_len = copyBounded(conn.identity_file_buf[0..], identity_file);
    conn.network_proxy = ssh_connection.network_proxy.Config.fromFields(
        profile_codec.profileField(profile, .proxy_type),
        profile_codec.profileField(profile, .proxy_host),
        profile_codec.profileField(profile, .proxy_port),
    ) orelse return null;
    if (!conn.network_proxy.allowsJump(proxy_jump)) return null;
    conn.auth_method = auth_method;
    conn.password_auth = conn.usesPasswordAuth();
    conn.legacy_algorithms = legacy_algorithms;
    return conn;
}

/// Cycle to the name of the SSH profile `delta` steps from `current` (matched
/// case-insensitively by name) in the order they appear in `content`, wrapping
/// around. The result is copied into `out` and the written slice is returned.
///
/// Returns "" when `content` holds no decodable profiles. When `current` is not
/// found, a positive/zero delta starts at the first profile and a negative delta
/// at the last, so the very first keypress always lands on a real profile.
pub fn cycleProfileName(content: []const u8, current: []const u8, delta: isize, out: []u8) []const u8 {
    var total: usize = 0;
    var found: ?usize = null;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (line.len == 0 or line[0] == '#') continue;
        const profile = profile_codec.decodeSshProfileLine(line) orelse continue;
        if (found == null and std.ascii.eqlIgnoreCase(current, profile_codec.profileField(&profile, .name))) {
            found = total;
        }
        total += 1;
    }
    if (total == 0) return out[0..0];

    const target: usize = if (found) |base| blk: {
        const span: isize = @intCast(total);
        break :blk @intCast(@mod(@as(isize, @intCast(base)) + delta, span));
    } else if (delta < 0) total - 1 else 0;

    var index: usize = 0;
    var walk = std.mem.splitScalar(u8, content, '\n');
    while (walk.next()) |line_raw| {
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (line.len == 0 or line[0] == '#') continue;
        const profile = profile_codec.decodeSshProfileLine(line) orelse continue;
        if (index == target) {
            const name = profile_codec.profileField(&profile, .name);
            const n = copyBounded(out, name);
            return out[0..n];
        }
        index += 1;
    }
    return out[0..0];
}

/// Destination buffer size for `listProfileNames`. Matches the port-forward
/// rule profile-name cap so the form can snapshot names without truncation.
pub const LIST_NAME_MAX: usize = 128;

/// Copy decodable SSH profile names from `content` into `names`/`lens` in file
/// order. Returns the number of names written, capped by the shorter of the
/// two destination slices.
pub fn listProfileNames(content: []const u8, names: [][LIST_NAME_MAX]u8, lens: []usize) usize {
    const cap = @min(names.len, lens.len);
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line_raw| {
        if (count >= cap) break;
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (line.len == 0 or line[0] == '#') continue;
        const profile = profile_codec.decodeSshProfileLine(line) orelse continue;
        const name = profile_codec.profileField(&profile, .name);
        if (name.len == 0) continue;
        lens[count] = copyBounded(names[count][0..], name);
        count += 1;
    }
    return count;
}

fn isSshTokenSafe(value: []const u8) bool {
    // A leading '-' would be parsed by ssh/scp as an option, not a user/host
    // (profiles can also arrive from sync, not only from the form).
    if (value.len == 0 or value[0] == '-') return false;
    for (value) |ch| {
        if (std.ascii.isAlphanumeric(ch)) continue;
        switch (ch) {
            '.', '-', '_', ':', '@' => {},
            else => return false,
        }
    }
    return true;
}

fn isPortTokenSafe(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |ch| {
        if (!std.ascii.isDigit(ch)) return false;
    }
    return true;
}

fn isIdentityFileSafe(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |ch| {
        if (ch < 0x20 or ch == 0x7f) return false;
    }
    return true;
}

fn copyBounded(dest: []u8, text: []const u8) usize {
    const n = @min(dest.len, text.len);
    @memcpy(dest[0..n], text[0..n]);
    return n;
}

fn appendEncodedProfileForTest(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), fields: []const []const u8) !void {
    for (fields, 0..) |field, idx| {
        if (idx > 0) try out.append(allocator, '\t');
        try appendHexFieldForTest(allocator, out, field);
    }
    try out.append(allocator, '\n');
}

fn appendHexFieldForTest(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), field: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (field) |ch| {
        try out.append(allocator, hex[ch >> 4]);
        try out.append(allocator, hex[ch & 0x0f]);
    }
}

test "ssh_profile_store: resolves connection from encoded ssh_hosts content" {
    var content: std.ArrayListUnmanaged(u8) = .empty;
    defer content.deinit(std.testing.allocator);
    try appendEncodedProfileForTest(std.testing.allocator, &content, &.{
        "devbox", "10.0.0.9", "alice", "secret", "2222", "jump@example.com:22",
    });

    const conn = findConnectionInContent(content.items, "devbox", true) orelse return error.ExpectedConnection;
    try std.testing.expectEqualStrings("alice", conn.user());
    try std.testing.expectEqualStrings("10.0.0.9", conn.host());
    try std.testing.expectEqualStrings("2222", conn.port());
    try std.testing.expectEqualStrings("secret", conn.password());
    try std.testing.expectEqualStrings("jump@example.com:22", conn.proxyJump());
    try std.testing.expectEqual(ssh_connection.SshAuthMethod.password, conn.auth_method);
    try std.testing.expect(conn.password_auth);
    try std.testing.expect(conn.legacy_algorithms);
}

test "ssh_profile_store: resolves key-auth connection from encoded ssh_hosts content" {
    var content: std.ArrayListUnmanaged(u8) = .empty;
    defer content.deinit(std.testing.allocator);
    try appendEncodedProfileForTest(std.testing.allocator, &content, &.{
        "keybox", "key.example", "alice", "", "22", "", "key", "C:/Users/alice/.ssh/id_ed25519",
    });

    const conn = findConnectionInContent(content.items, "keybox", false) orelse return error.ExpectedConnection;
    try std.testing.expectEqual(ssh_connection.SshAuthMethod.key, conn.auth_method);
    try std.testing.expectEqualStrings("C:/Users/alice/.ssh/id_ed25519", conn.identityFile());
    try std.testing.expect(!conn.password_auth);
}

test "ssh_profile_store: name-or-host lookup prefers name then host" {
    var content: std.ArrayListUnmanaged(u8) = .empty;
    defer content.deinit(std.testing.allocator);
    try appendEncodedProfileForTest(std.testing.allocator, &content, &.{
        "CPU", "10.0.0.9", "alice", "", "22", "",
    });

    const by_name = findConnectionInContentByNameOrHost(content.items, "cpu", false) orelse return error.ExpectedConnection;
    try std.testing.expectEqualStrings("10.0.0.9", by_name.host());
    const by_host = findConnectionInContentByNameOrHost(content.items, "10.0.0.9", false) orelse return error.ExpectedConnection;
    try std.testing.expectEqualStrings("alice", by_host.user());
    try std.testing.expect(findConnectionInContentByNameOrHost(content.items, "missing", false) == null);
}

test "ssh_profile_store: rejects unsafe profile fields" {
    var content: std.ArrayListUnmanaged(u8) = .empty;
    defer content.deinit(std.testing.allocator);
    try appendEncodedProfileForTest(std.testing.allocator, &content, &.{
        "bad", "host;rm -rf /", "alice", "", "22", "",
    });

    try std.testing.expect(findConnectionInContent(content.items, "bad", false) == null);
}

test "ssh_profile_store: loadProfilesFromContent decodes bounded profiles" {
    var content: std.ArrayListUnmanaged(u8) = .empty;
    defer content.deinit(std.testing.allocator);
    try appendEncodedProfileForTest(std.testing.allocator, &content, &.{ "one", "10.0.0.1", "alice", "", "22", "" });
    try appendEncodedProfileForTest(std.testing.allocator, &content, &.{ "two", "10.0.0.2", "bob", "", "2202", "" });

    var profiles: [1]profile_codec.SshProfile = undefined;
    const count = loadProfilesFromContent(content.items, &profiles);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqualStrings("one", profile_codec.profileField(&profiles[0], .name));
}

test "ssh_profile_store: appendProfileLine writes all SSH fields as hex" {
    var profile = profile_codec.makeSshProfile("lab", "host", "user", "22");
    profile_codec.copySshProfileField(&profile, .password, "secret");
    profile_codec.copySshProfileField(&profile, .proxy_jump, "jump");
    profile_codec.copySshProfileField(&profile, .auth_method, "password");
    profile_codec.copySshProfileField(&profile, .identity_file, "id");

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try appendProfileLine(std.testing.allocator, &out, &profile);

    const decoded = profile_codec.decodeSshProfileLine(std.mem.trimEnd(u8, out.items, "\n")) orelse return error.ExpectedProfile;
    try std.testing.expectEqualStrings("lab", profile_codec.profileField(&decoded, .name));
    try std.testing.expectEqualStrings("secret", profile_codec.profileField(&decoded, .password));
    try std.testing.expectEqualStrings("id", profile_codec.profileField(&decoded, .identity_file));
}

test "ssh_profile_store: cycleProfileName steps through profiles and wraps" {
    var content: std.ArrayListUnmanaged(u8) = .empty;
    defer content.deinit(std.testing.allocator);
    try appendEncodedProfileForTest(std.testing.allocator, &content, &.{ "devbox", "10.0.0.1", "a", "", "22", "" });
    try appendEncodedProfileForTest(std.testing.allocator, &content, &.{ "lab", "10.0.0.2", "a", "", "22", "" });
    try appendEncodedProfileForTest(std.testing.allocator, &content, &.{ "prod", "10.0.0.3", "a", "", "22", "" });

    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("lab", cycleProfileName(content.items, "devbox", 1, &buf));
    try std.testing.expectEqualStrings("prod", cycleProfileName(content.items, "devbox", -1, &buf));
    try std.testing.expectEqualStrings("devbox", cycleProfileName(content.items, "prod", 1, &buf));
    // Case-insensitive match on the current name.
    try std.testing.expectEqualStrings("prod", cycleProfileName(content.items, "LAB", 1, &buf));
}

test "ssh_profile_store: cycleProfileName falls back when current is unknown" {
    var content: std.ArrayListUnmanaged(u8) = .empty;
    defer content.deinit(std.testing.allocator);
    try appendEncodedProfileForTest(std.testing.allocator, &content, &.{ "devbox", "10.0.0.1", "a", "", "22", "" });
    try appendEncodedProfileForTest(std.testing.allocator, &content, &.{ "prod", "10.0.0.3", "a", "", "22", "" });

    var buf: [128]u8 = undefined;
    // Empty/unknown current: forward picks the first, backward picks the last.
    try std.testing.expectEqualStrings("devbox", cycleProfileName(content.items, "", 1, &buf));
    try std.testing.expectEqualStrings("devbox", cycleProfileName(content.items, "", 0, &buf));
    try std.testing.expectEqualStrings("prod", cycleProfileName(content.items, "missing", -1, &buf));
}

test "ssh_profile_store: cycleProfileName returns empty without profiles" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("", cycleProfileName("# only comments\n", "devbox", 1, &buf));
    try std.testing.expectEqualStrings("", cycleProfileName("", "", -1, &buf));
}

test "ssh_profile_store: listProfileNames copies names in file order" {
    var content: std.ArrayListUnmanaged(u8) = .empty;
    defer content.deinit(std.testing.allocator);
    try appendEncodedProfileForTest(std.testing.allocator, &content, &.{ "CPU2", "10.0.0.1", "a", "", "22", "" });
    try content.appendSlice(std.testing.allocator, "# skip\n");
    try appendEncodedProfileForTest(std.testing.allocator, &content, &.{ "CPU3", "10.0.0.2", "a", "", "22", "" });

    var names: [4][LIST_NAME_MAX]u8 = undefined;
    var lens: [4]usize = undefined;
    const count = listProfileNames(content.items, names[0..], lens[0..]);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqualStrings("CPU2", names[0][0..lens[0]]);
    try std.testing.expectEqualStrings("CPU3", names[1][0..lens[1]]);
}

test "ssh_profile_store: listProfileNames respects destination cap and skips empty content" {
    var names: [1][LIST_NAME_MAX]u8 = undefined;
    var lens: [1]usize = undefined;
    try std.testing.expectEqual(@as(usize, 0), listProfileNames("# only comments\n", names[0..], lens[0..]));

    var content: std.ArrayListUnmanaged(u8) = .empty;
    defer content.deinit(std.testing.allocator);
    try appendEncodedProfileForTest(std.testing.allocator, &content, &.{ "a", "10.0.0.1", "u", "", "22", "" });
    try appendEncodedProfileForTest(std.testing.allocator, &content, &.{ "b", "10.0.0.2", "u", "", "22", "" });
    try std.testing.expectEqual(@as(usize, 1), listProfileNames(content.items, names[0..], lens[0..]));
    try std.testing.expectEqualStrings("a", names[0][0..lens[0]]);
}

test "profile network routes validate endpoints and reject jump plus proxy" {
    var p = profile_codec.makeSshProfile("Proxy", "host.test", "alice", "22");
    profile_codec.copySshProfileField(&p, .proxy_type, "socks5");
    profile_codec.copySshProfileField(&p, .proxy_host, "127.0.0.1");
    profile_codec.copySshProfileField(&p, .proxy_port, "7897");
    const conn = connectionFromProfile(&p, false).?;
    try std.testing.expectEqual(ssh_connection.network_proxy.Kind.socks5, conn.network_proxy.kind);
    try std.testing.expect(std.mem.startsWith(u8, conn.network_proxy.option(), "ProxyCommand="));
    profile_codec.copySshProfileField(&p, .proxy_jump, "bastion");
    try std.testing.expect(connectionFromProfile(&p, false) == null);
    profile_codec.copySshProfileField(&p, .proxy_jump, "");
    profile_codec.copySshProfileField(&p, .proxy_port, "0");
    try std.testing.expect(connectionFromProfile(&p, false) == null);
}
