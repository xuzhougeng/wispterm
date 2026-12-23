//! Encryption at rest for the secret column of the saved-profile files:
//! `ssh_hosts` (password) and `ai_profiles` (API key). Both stay
//! tab-separated hex lines; only that column changes, from hex to
//! `sealed1:<base64>`, XChaCha20-Poly1305 under the password store's OS-held
//! key (platform/vault_key.zig).
//!
//! The columns that say where the secret is sent (host, port, jump host, proxy,
//! base URL) are authenticated with it. Editing them in the file therefore
//! makes the secret unreadable instead of sending it to another server.
//!
//! Callers work on *opened* content, the hex form the codecs always parsed:
//! `readFile` opens it and converts a file written by an older version in
//! place, `writeFile` seals it again. A secret that cannot be opened (Keychain
//! refused, file from another computer) reads as empty and is kept on disk.
const app_io = @import("../runtime.zig");
const std = @import("std");
const builtin = @import("builtin");
const crypto = @import("../sync/crypto.zig");
const vault_key = @import("../platform/vault_key.zig");
const platform_atomic_file = @import("../platform/atomic_file.zig");
const profile_codec = @import("../renderer/overlays/profile_codec.zig");
const WipingAllocator = @import("../sync/wiping_allocator.zig").WipingAllocator;

const SshField = profile_codec.SshField;
const AiField = profile_codec.AiField;

pub const MAX_FILE_BYTES = 16 * 1024 * 1024;
/// Not hex, so a version that predates sealing skips the line (and keeps it
/// when it saves) rather than using the ciphertext as a password.
const PREFIX = "sealed1:";
const KEY_RETRY_MS = 60 * std.time.ms_per_s;

pub const Kind = enum {
    ssh,
    ai,

    pub fn secretColumn(kind: Kind) usize {
        return switch (kind) {
            .ssh => @backingInt(SshField.password),
            .ai => @backingInt(AiField.api_key),
        };
    }

    fn isDestination(kind: Kind, column: usize) bool {
        return switch (kind) {
            .ssh => switch (column) {
                @backingInt(SshField.ip), @backingInt(SshField.port), @backingInt(SshField.proxy_jump), @backingInt(SshField.proxy_type), @backingInt(SshField.proxy_host), @backingInt(SshField.proxy_port) => true,
                else => false,
            },
            .ai => column == @backingInt(AiField.base_url),
        };
    }
};

pub const Opened = struct {
    /// Every secret as hex, like the files before sealing; "" when locked.
    content: []u8,
    /// Sealed secrets that could not be opened.
    locked: usize = 0,
    /// Secrets that were not sealed in the file.
    unsealed: usize = 0,

    pub fn deinit(self: Opened, allocator: std.mem.Allocator) void {
        std.crypto.secureZero(u8, self.content);
        allocator.free(self.content);
    }
};

// ---------------------------------------------------------------------------
// Files
// ---------------------------------------------------------------------------

/// Serializes read-convert and write within the app (UI thread, sync and
/// digest workers), so a conversion never undoes a save.
var file_mutex: app_io.Mutex = .{};

/// Read and open a profile file, sealing it in place if it still holds
/// unsealed secrets. Release with `Opened.deinit`.
pub fn readFile(allocator: std.mem.Allocator, path: []const u8, kind: Kind) !Opened {
    file_mutex.lock();
    defer file_mutex.unlock();
    const raw = try readRaw(allocator, path);
    defer wipeFree(allocator, raw);
    const opened = try open(allocator, raw, kind);
    errdefer opened.deinit(allocator);
    if (opened.locked > 0) try Withheld.remember(raw, kind);
    if (opened.unsealed > 0) convert(allocator, path, raw, kind) catch |err| {
        // The file stays as it was, so nothing is lost; the next load retries.
        std.log.warn("profile seal: could not encrypt saved {t} profiles: {t}", .{ kind, err });
    };
    return opened;
}

/// Seal opened content and replace the file. Fails rather than writing a
/// secret in the clear when the key is unavailable.
pub fn writeFile(allocator: std.mem.Allocator, path: []const u8, kind: Kind, content: []const u8) !void {
    file_mutex.lock();
    defer file_mutex.unlock();
    const disk = readRaw(allocator, path) catch |err| switch (err) {
        error.FileNotFound => try allocator.alloc(u8, 0),
        else => return err,
    };
    defer wipeFree(allocator, disk);
    const sealed = try seal(allocator, content, disk, kind);
    defer allocator.free(sealed);
    try writeRaw(path, sealed);
}

fn convert(allocator: std.mem.Allocator, path: []const u8, raw: []const u8, kind: Kind) !void {
    const sealed = try seal(allocator, raw, raw, kind);
    defer allocator.free(sealed);
    // Getting the key can wait on a Keychain prompt; another WispTerm process
    // may have saved meanwhile.
    const now = try readRaw(allocator, path);
    defer wipeFree(allocator, now);
    if (!std.mem.eql(u8, now, raw)) return error.ChangedMeanwhile;
    try writeRaw(path, sealed);
}

/// Sealed secrets this process has handed out as empty. A cached list may save
/// that empty value back long after the key works again, which must not count
/// as the user clearing the password. Guarded by `file_mutex`.
const Withheld = struct {
    var hashes: std.AutoHashMapUnmanaged(u64, void) = .empty;

    fn remember(raw: []const u8, kind: Kind) !void {
        var lines = std.mem.splitScalar(u8, raw, '\n');
        while (lines.next()) |text| {
            const line = Line.parse(text, kind) orelse continue;
            if (line.isSealed()) try hashes.put(std.heap.page_allocator, std.hash.Wyhash.hash(0, line.secret), {});
        }
    }

    fn has(sealed: []const u8) bool {
        return hashes.contains(std.hash.Wyhash.hash(0, sealed));
    }
};

fn readRaw(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(app_io.io(), path, allocator, .limited(MAX_FILE_BYTES));
}

fn writeRaw(path: []const u8, data: []const u8) !void {
    try platform_atomic_file.writeFileReplaceSafeWithOptions(path, data, .{
        .mode = if (builtin.os.tag == .windows) 0o666 else 0o600,
    });
}

fn wipeFree(allocator: std.mem.Allocator, bytes: []u8) void {
    std.crypto.secureZero(u8, bytes);
    allocator.free(bytes);
}

// ---------------------------------------------------------------------------
// Content
// ---------------------------------------------------------------------------

/// Sealed (or older, unsealed) file content to opened content.
pub fn open(allocator: std.mem.Allocator, content: []const u8, kind: Kind) !Opened {
    var wiping = WipingAllocator{ .child = allocator };
    var arena = std.heap.ArenaAllocator.init(wiping.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var result = Opened{ .content = &.{} };
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw| {
        if (Line.parse(raw, kind)) |line| {
            try out.appendSlice(a, line.before);
            if (!line.isSealed()) {
                if (line.secret.len > 0 and try line.decode(a) != null) result.unsealed += 1;
                try out.appendSlice(a, line.secret);
            } else if (line.unseal(a, line.secret)) |plain| {
                try out.print(a, "{X}", .{plain});
            } else |_| result.locked += 1;
            try out.appendSlice(a, line.after);
        } else try out.appendSlice(a, raw);
        if (lines.index != null) try out.append(a, '\n');
    }
    result.content = try allocator.dupe(u8, out.items);
    return result;
}

/// Opened content to file content. `disk` is what the file holds now: an
/// unchanged secret keeps its sealed text, and one that was locked when the
/// caller read it (so it comes back empty) is not lost.
fn seal(allocator: std.mem.Allocator, content: []const u8, disk: []const u8, kind: Kind) ![]u8 {
    var wiping = WipingAllocator{ .child = allocator };
    var arena = std.heap.ArenaAllocator.init(wiping.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw| {
        if (Line.parse(raw, kind)) |line| {
            try out.appendSlice(a, line.before);
            try out.appendSlice(a, try sealedSecret(a, line, disk));
            try out.appendSlice(a, line.after);
        } else try out.appendSlice(a, raw);
        if (lines.index != null) try out.append(a, '\n');
    }
    return allocator.dupe(u8, out.items);
}

fn sealedSecret(a: std.mem.Allocator, line: Line, disk: []const u8) ![]const u8 {
    if (line.isSealed()) return line.secret;
    // Not a secret any parser here accepts; leave the damaged line alone.
    const plain = try line.decode(a) orelse return line.secret;
    const destination = try line.context(a);
    var it = std.mem.splitScalar(u8, disk, '\n');
    while (it.next()) |raw| {
        const old = Line.parse(raw, line.kind) orelse continue;
        if (!old.isSealed() or !std.mem.eql(u8, old.name(), line.name())) continue;
        if (plain.len == 0) {
            // Sealed for another server it could never open again.
            if (!std.mem.eql(u8, try old.context(a), destination)) continue;
            if (Withheld.has(old.secret)) return old.secret;
            _ = old.unseal(a, old.secret) catch return old.secret;
        } else {
            const same = line.unseal(a, old.secret) catch continue;
            if (std.mem.eql(u8, same, plain)) return old.secret;
        }
    }
    if (plain.len == 0) return "";
    const box = try crypto.seal(a, try sealingKey(a), destination, plain);
    return a.print("{s}{s}", .{ PREFIX, try crypto.base64Alloc(a, box) });
}

/// One profile line, split around its secret column.
const Line = struct {
    kind: Kind,
    text: []const u8,
    before: []const u8,
    secret: []const u8,
    after: []const u8,

    /// Null for comments, blank lines and lines without the column.
    fn parse(raw: []const u8, kind: Kind) ?Line {
        const text = std.mem.trimEnd(u8, raw, "\r");
        if (text.len == 0 or text[0] == '#') return null;
        var start: usize = 0;
        for (0..kind.secretColumn()) |_| {
            start = (std.mem.indexOfScalarPos(u8, text, start, '\t') orelse return null) + 1;
        }
        const end = std.mem.indexOfScalarPos(u8, text, start, '\t') orelse text.len;
        return .{ .kind = kind, .text = text, .before = raw[0..start], .secret = raw[start..end], .after = raw[end..] };
    }

    fn isSealed(self: Line) bool {
        return std.mem.startsWith(u8, self.secret, PREFIX);
    }

    fn name(self: Line) []const u8 {
        return self.text[0 .. std.mem.indexOfScalar(u8, self.text, '\t') orelse self.text.len];
    }

    /// The unsealed secret's bytes; null when the column is not valid hex.
    fn decode(self: Line, a: std.mem.Allocator) !?[]const u8 {
        const plain = try a.alloc(u8, self.secret.len / 2);
        _ = profile_codec.decodeHexFieldToSlice(self.secret, plain) orelse return null;
        return plain;
    }

    /// Where the secret goes, as authenticated data.
    fn context(self: Line, a: std.mem.Allocator) ![]const u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        try out.print(a, "wispterm-profile-{t}", .{self.kind});
        var columns = std.mem.splitScalar(u8, self.text, '\t');
        var column: usize = 0;
        while (columns.next()) |value| : (column += 1) {
            if (value.len > 0 and self.kind.isDestination(column)) try out.print(a, "\n{d}={s}", .{ column, value });
        }
        return out.items;
    }

    /// Open `sealed` as this line's secret.
    fn unseal(self: Line, a: std.mem.Allocator, sealed: []const u8) ![]u8 {
        const box = try crypto.unbase64Alloc(a, sealed[PREFIX.len..]);
        return crypto.open(a, try sealingKey(a), try self.context(a), box);
    }
};

// ---------------------------------------------------------------------------
// Key
// ---------------------------------------------------------------------------

/// Kept for the life of the process: profiles are read on every agent tool
/// call, too often to ask the Keychain. The app holds the opened profiles in
/// memory anyway.
const KeyCache = struct {
    var mutex: app_io.Mutex = .{};
    var key: ?vault_key.Key = null;
    var retry_at_ms: i64 = 0;
};

threadlocal var test_key_unavailable = false;

fn sealingKey(allocator: std.mem.Allocator) !vault_key.Key {
    // Tests never touch the OS keychain (same rule as credential/store.zig).
    if (builtin.is_test) return if (test_key_unavailable) error.KeychainUnavailable else @splat(0x42);
    KeyCache.mutex.lock();
    defer KeyCache.mutex.unlock();
    if (KeyCache.key) |key| return key;
    // After a refusal, do not prompt again for every line and every call.
    const now = app_io.milliTimestamp();
    if (now < KeyCache.retry_at_ms) return error.KeychainUnavailable;
    KeyCache.key = vault_key.loadOrCreate(allocator) catch |err| {
        KeyCache.retry_at_ms = app_io.milliTimestamp() + KEY_RETRY_MS;
        return err;
    };
    return KeyCache.key.?;
}

// ---------------------------------------------------------------------------
// Tests. Every profile and password here is made up.
// ---------------------------------------------------------------------------

const TestFile = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    fn init(data: []const u8) !TestFile {
        const a = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(app_io.io(), .{ .sub_path = "profiles", .data = data });
        const root = try tmp.dir.realPathFileAlloc(app_io.io(), ".", a);
        defer a.free(root);
        return .{ .tmp = tmp, .path = try std.fs.path.join(a, &.{ root, "profiles" }) };
    }

    fn deinit(self: *TestFile) void {
        std.testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn expectOpens(self: *TestFile, kind: Kind, expected: []const u8, locked: usize) !void {
        const opened = try readFile(std.testing.allocator, self.path, kind);
        defer opened.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(expected, opened.content);
        try std.testing.expectEqual(locked, opened.locked);
    }
};

// lab / h1 / u / "Fake-Pw-83x!" / 22, then a key-auth profile without one.
const TEST_SECRET = "46616B652D50772D38337821";
const TEST_SSH = "# header\n6C6162\t6831\t75\t" ++ TEST_SECRET ++ "\t3232\n6B6579\t6832\t75\t\t3232\n";

test "an older file is sealed in place on first read and still reads the same" {
    var file = try TestFile.init(TEST_SSH);
    defer file.deinit();
    try file.expectOpens(.ssh, TEST_SSH, 0);

    const raw = try readRaw(std.testing.allocator, file.path);
    defer std.testing.allocator.free(raw);
    try std.testing.expect(std.mem.indexOf(u8, raw, TEST_SECRET) == null);
    try std.testing.expect(std.mem.startsWith(u8, raw, "# header\n6C6162\t6831\t75\t" ++ PREFIX));
    try std.testing.expect(std.mem.endsWith(u8, raw, "\t3232\n6B6579\t6832\t75\t\t3232\n"));
    if (builtin.os.tag != .windows) {
        const stat = try std.Io.Dir.cwd().statFile(app_io.io(), file.path, .{});
        try std.testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
    }

    try file.expectOpens(.ssh, TEST_SSH, 0);
    // Saving unchanged profiles does not rewrite their ciphertext.
    try writeFile(std.testing.allocator, file.path, .ssh, TEST_SSH);
    const again = try readRaw(std.testing.allocator, file.path);
    defer std.testing.allocator.free(again);
    try std.testing.expectEqualStrings(raw, again);
}

test "API keys are sealed too and other AI columns stay readable" {
    const line = "6D61696E\t75726C\t" ++ TEST_SECRET ++ "\t6D6F64656C\t737973\r\n";
    var file = try TestFile.init(line);
    defer file.deinit();
    try file.expectOpens(.ai, line, 0);
    const raw = try readRaw(std.testing.allocator, file.path);
    defer std.testing.allocator.free(raw);
    try std.testing.expect(std.mem.indexOf(u8, raw, TEST_SECRET) == null);
    try std.testing.expect(std.mem.endsWith(u8, raw, "\t6D6F64656C\t737973\r\n"));
}

test "a sealed password does not open for another host, port, route or profile kind" {
    const a = std.testing.allocator;
    var file = try TestFile.init(TEST_SSH);
    defer file.deinit();
    try file.expectOpens(.ssh, TEST_SSH, 0);
    const raw = try readRaw(a, file.path);
    defer a.free(raw);
    for ([_][2][]const u8{
        .{ "\t6831\t", "\t6832\t" }, // host
        .{ "\t3232\n6B", "\t3233\n6B" }, // port
        .{ "\t3232\n6B", "\t3232\t6A756D70\n6B" }, // jump host
    }) |edit| {
        const moved = try std.mem.replaceOwned(u8, a, raw, edit[0], edit[1]);
        defer a.free(moved);
        const opened = try open(a, moved, .ssh);
        defer opened.deinit(a);
        try std.testing.expectEqual(@as(usize, 1), opened.locked);
        try std.testing.expect(std.mem.indexOf(u8, opened.content, TEST_SECRET) == null);
    }
    // Renaming the profile or changing the user keeps it.
    const renamed = try std.mem.replaceOwned(u8, a, raw, "6C6162\t6831\t75", "6C6163\t6831\t76");
    defer a.free(renamed);
    const opened = try open(a, renamed, .ssh);
    defer opened.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), opened.locked);
}

test "without the key nothing is lost and nothing is written in the clear" {
    const a = std.testing.allocator;
    var file = try TestFile.init(TEST_SSH);
    defer file.deinit();
    test_key_unavailable = true;
    defer test_key_unavailable = false;
    // An older file still works and stays as it is.
    try file.expectOpens(.ssh, TEST_SSH, 0);
    const untouched = try readRaw(a, file.path);
    defer a.free(untouched);
    try std.testing.expectEqualStrings(TEST_SSH, untouched);

    test_key_unavailable = false;
    try file.expectOpens(.ssh, TEST_SSH, 0);
    const raw = try readRaw(a, file.path);
    defer a.free(raw);

    // Locked: the password reads as empty; saving that keeps the sealed one.
    test_key_unavailable = true;
    const blank = "# header\n6C6162\t6831\t75\t\t3232\n6B6579\t6832\t75\t\t3232\n";
    try file.expectOpens(.ssh, blank, 1);
    try writeFile(a, file.path, .ssh, blank);
    const kept = try readRaw(a, file.path);
    defer a.free(kept);
    try std.testing.expectEqualStrings(raw, kept);
    try std.testing.expectError(error.KeychainUnavailable, writeFile(a, file.path, .ssh, "6E6577\t6833\t75\t" ++ TEST_SECRET ++ "\t3232\n"));

    // The key is back, but the list cached while it was not still holds the
    // empty password: saving it keeps the real one.
    test_key_unavailable = false;
    try writeFile(a, file.path, .ssh, blank);
    try file.expectOpens(.ssh, TEST_SSH, 0);
}

test "a password the user clears is removed" {
    var file = try TestFile.init(TEST_SSH);
    defer file.deinit();
    try file.expectOpens(.ssh, TEST_SSH, 0);
    const blank = "# header\n6C6162\t6831\t75\t\t3232\n6B6579\t6832\t75\t\t3232\n";
    try writeFile(std.testing.allocator, file.path, .ssh, blank);
    try file.expectOpens(.ssh, blank, 0);
}

test "a damaged line does not keep the other secrets from being sealed" {
    const a = std.testing.allocator;
    const damaged = "626164\t6833\t75\tzz9\t3232\n";
    var file = try TestFile.init(TEST_SSH ++ damaged);
    defer file.deinit();
    try file.expectOpens(.ssh, TEST_SSH ++ damaged, 0);
    const raw = try readRaw(a, file.path);
    defer a.free(raw);
    try std.testing.expect(std.mem.indexOf(u8, raw, TEST_SECRET) == null);
    try std.testing.expect(std.mem.endsWith(u8, raw, damaged));
}
