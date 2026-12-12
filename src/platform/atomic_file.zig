//! Replace-safe file writes for persisted application state.

const app_io = @import("../runtime.zig");
const std = @import("std");
const builtin = @import("builtin");

const WINDOWS_RENAME_RETRY_ATTEMPTS: u8 = 20;
const WINDOWS_RENAME_RETRY_DELAY_NS: u64 = 10 * std.time.ns_per_ms;

pub const WriteOptions = struct {
    mode: u32 = 0o666,
    sync_file: bool = false,
    sync_parent_dir: bool = false,
};

/// Write `data` to `path` through `std.Io.File.Atomic`.
///
/// Keeps platform-specific replacement semantics and temporary file cleanup
/// details out of callers that only need a durable replace-safe write.
pub fn writeFileReplaceSafe(path: []const u8, data: []const u8) !void {
    try writeFileReplaceSafeWithOptions(path, data, .{});
}

/// Same as `writeFileReplaceSafe`, with opt-in sync knobs for state that needs
/// stronger power-loss durability than the default crash-safe replace.
pub fn writeFileReplaceSafeWithOptions(path: []const u8, data: []const u8, options: WriteOptions) !void {
    var atomic = try std.Io.Dir.cwd().createFileAtomic(app_io.io(), path, .{
        .replace = true,
        .permissions = app_io.permissions(options.mode),
        .make_path = true,
    });
    defer atomic.deinit(app_io.io());
    try atomic.file.writeStreamingAll(app_io.io(), data);
    if (options.sync_file) try atomic.file.sync(app_io.io());
    try renameIntoPlaceReplaceSafe(&atomic);
    if (options.sync_parent_dir) syncParentDir(path);
}

/// Rename an absolute path, retrying the short-lived Windows AccessDenied
/// window that can appear after files or directories were just closed.
pub fn renameAbsoluteRetryingAccessDenied(old_path: []const u8, new_path: []const u8) !void {
    if (builtin.os.tag != .windows) {
        try std.Io.Dir.renameAbsolute(old_path, new_path, app_io.io());
        return;
    }

    var attempts: u8 = 0;
    while (true) : (attempts += 1) {
        std.Io.Dir.renameAbsolute(old_path, new_path, app_io.io()) catch |err| switch (err) {
            error.AccessDenied => {
                if (attempts >= WINDOWS_RENAME_RETRY_ATTEMPTS) return err;
                app_io.sleep(WINDOWS_RENAME_RETRY_DELAY_NS);
                continue;
            },
            else => return err,
        };
        return;
    }
}

fn renameIntoPlaceReplaceSafe(atomic: *std.Io.File.Atomic) !void {
    if (builtin.os.tag != .windows) {
        try atomic.replace(app_io.io());
        return;
    }

    var attempts: u8 = 0;
    while (true) : (attempts += 1) {
        atomic.replace(app_io.io()) catch |err| switch (err) {
            error.AccessDenied => {
                if (attempts >= WINDOWS_RENAME_RETRY_ATTEMPTS) return err;
                app_io.sleep(WINDOWS_RENAME_RETRY_DELAY_NS);
                continue;
            },
            else => return err,
        };
        return;
    }
}

test "platform atomic file retry helper renames absolute directories" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(app_io.io(), ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const stage = try std.fs.path.join(std.testing.allocator, &.{ root, "stage" });
    defer std.testing.allocator.free(stage);
    const final = try std.fs.path.join(std.testing.allocator, &.{ root, "final" });
    defer std.testing.allocator.free(final);

    try tmp.dir.createDirPath(app_io.io(), "stage");
    try tmp.dir.writeFile(app_io.io(), .{ .sub_path = "stage/file.txt", .data = "ok" });

    try renameAbsoluteRetryingAccessDenied(stage, final);

    const got = try tmp.dir.readFileAlloc(app_io.io(), "final/file.txt", std.testing.allocator, .limited(8));
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("ok", got);
}

fn syncParentDir(path: []const u8) void {
    if (builtin.os.tag == .windows) return;
    const parent = std.fs.path.dirname(path) orelse ".";
    var dir = std.Io.Dir.cwd().openDir(app_io.io(), parent, .{}) catch return;
    defer dir.close(app_io.io());
    _ = std.c.fsync(dir.handle);
}

test "platform atomic file replaces existing contents" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(app_io.io(), ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const path = try std.fs.path.join(std.testing.allocator, &.{ root, "state.json" });
    defer std.testing.allocator.free(path);

    try writeFileReplaceSafe(path, "old");
    try writeFileReplaceSafe(path, "new");

    const got = try tmp.dir.readFileAlloc(app_io.io(), "state.json", std.testing.allocator, .limited(16));
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("new", got);
}

test "platform atomic file can replace existing contents with an empty file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(app_io.io(), ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const path = try std.fs.path.join(std.testing.allocator, &.{ root, "state.json" });
    defer std.testing.allocator.free(path);

    try writeFileReplaceSafe(path, "old");
    try writeFileReplaceSafe(path, "");

    const got = try tmp.dir.readFileAlloc(app_io.io(), "state.json", std.testing.allocator, .limited(16));
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("", got);
}

test "platform atomic file creates parent directories" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(app_io.io(), ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const path = try std.fs.path.join(std.testing.allocator, &.{ root, "nested", "state.json" });
    defer std.testing.allocator.free(path);

    try writeFileReplaceSafe(path, "new");

    const got = try tmp.dir.readFileAlloc(app_io.io(), "nested/state.json", std.testing.allocator, .limited(16));
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("new", got);
}

test "platform atomic file preserves requested file mode" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(app_io.io(), ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const path = try std.fs.path.join(std.testing.allocator, &.{ root, "secret.json" });
    defer std.testing.allocator.free(path);

    try writeFileReplaceSafeWithOptions(path, "secret", .{ .mode = 0o600 });

    const stat = try tmp.dir.statFile(app_io.io(), "secret.json", .{});
    try std.testing.expectEqual(@as(u32, 0o600), stat.permissions.toMode() & 0o777);
}

test "platform atomic file optional sync path writes successfully" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(app_io.io(), ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const path = try std.fs.path.join(std.testing.allocator, &.{ root, "durable.json" });
    defer std.testing.allocator.free(path);

    try writeFileReplaceSafeWithOptions(path, "durable", .{ .sync_file = true, .sync_parent_dir = true });

    const got = try tmp.dir.readFileAlloc(app_io.io(), "durable.json", std.testing.allocator, .limited(16));
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("durable", got);
}
