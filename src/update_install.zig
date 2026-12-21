const app_io = @import("runtime.zig");
const std = @import("std");
const build_options = @import("build_options");
const platform_dirs = @import("platform/dirs.zig");
const platform_http = @import("platform/http_client.zig");
const platform_update_package = @import("platform/update_package.zig");
const update_check = @import("update_check.zig");

pub fn runtimePackage(webview_enabled: bool, has_embedded_browser_payload: bool) update_check.ReleasePackage {
    return platform_update_package.runtimePackage(
        build_options.gpu_backend,
        webview_enabled,
        has_embedded_browser_payload,
    );
}

pub fn defaultPackage() update_check.ReleasePackage {
    return platform_update_package.runtimePackage(
        build_options.gpu_backend,
        build_options.webview,
        false,
    );
}

pub fn currentPackage(allocator: std.mem.Allocator) !update_check.ReleasePackage {
    return platform_update_package.currentPackage(
        allocator,
        build_options.webview,
        build_options.gpu_backend,
    );
}

/// Absolute path the release asset is saved to: the user's Downloads folder
/// joined with the asset's original file name (e.g. the release `.zip`).
pub fn downloadDestPath(allocator: std.mem.Allocator, asset_name: []const u8) ![]u8 {
    const downloads = try platform_dirs.downloadsDir(allocator);
    defer allocator.free(downloads);
    return try std.fs.path.join(allocator, &.{ downloads, asset_name });
}

/// Download `url` to `dest_path`, overwriting any existing file with that name.
/// Writes to a `.part` sibling first and renames into place so a failed or
/// interrupted download never leaves a truncated file at `dest_path`.
pub fn downloadAsset(allocator: std.mem.Allocator, url: []const u8, dest_path: []const u8) !void {
    return downloadAssetAccept(allocator, url, dest_path, null);
}

/// Like `downloadAsset`, but additionally sends an `Accept: <accept>` header when
/// `accept != null`. Used to fetch GitHub file contents via the Contents API
/// (`Accept: application/vnd.github.raw`) so downloads stay on the api.github.com
/// host instead of raw.githubusercontent.com.
pub fn downloadAssetAccept(allocator: std.mem.Allocator, url: []const u8, dest_path: []const u8, accept: ?[]const u8) !void {
    if (std.fs.path.dirname(dest_path)) |dir_path| {
        try std.Io.Dir.cwd().createDirPath(app_io.io(), dir_path);
    }

    const temp_path = try std.mem.concat(allocator, u8, &.{ dest_path, ".part" });
    defer allocator.free(temp_path);
    std.Io.Dir.deleteFileAbsolute(app_io.io(), temp_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    errdefer std.Io.Dir.deleteFileAbsolute(app_io.io(), temp_path) catch {};

    // Use the platform HTTP facade rather than std.http.Client directly. On
    // Windows this is WinHTTP, which follows the system proxy and redirect
    // policy used by the rest of WispTerm. The old direct client could not
    // reach GitHub on machines whose network required a Windows proxy.
    var headers: [2]platform_http.Header = undefined;
    var header_count: usize = 1;
    headers[0] = .{ .name = "User-Agent", .value = "wispterm" };
    if (accept) |acc| {
        headers[header_count] = .{ .name = "Accept", .value = acc };
        header_count += 1;
    }

    var response = try platform_http.fetch(allocator, .{
        .method = .GET,
        .url = url,
        .headers = headers[0..header_count],
    });
    defer response.deinit(allocator);
    if (response.status != 200) return error.DownloadFailed;
    // Release assets are currently small, but keep a hard bound so a bad URL
    // cannot make the updater consume unbounded memory before writing the
    // atomic `.part` file.
    if (response.body.len > 512 * 1024 * 1024) return error.DownloadTooLarge;

    {
        var out = try std.Io.Dir.createFileAbsolute(app_io.io(), temp_path, .{ .truncate = true });
        errdefer out.close(app_io.io());
        try out.writeStreamingAll(app_io.io(), response.body);
        out.close(app_io.io());
    }

    // Replace any earlier download of the same release sitting in Downloads.
    std.Io.Dir.deleteFileAbsolute(app_io.io(), dest_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    try std.Io.Dir.renameAbsolute(temp_path, dest_path, app_io.io());
}

/// HTTP GET `url` into an owned byte slice (caller frees). Errors on non-200 or
/// a body larger than `max_bytes`. Network I/O — not unit-tested, validated
/// manually like `downloadAsset`.
pub fn httpGetAlloc(allocator: std.mem.Allocator, url: []const u8, max_bytes: usize) ![]u8 {
    var client: std.http.Client = .{
        .io = app_io.io(),
        .allocator = allocator,
        .write_buffer_size = 16 * 1024,
    };
    defer client.deinit();

    var body: std.Io.Writer.Allocating = .init(allocator);
    defer body.deinit();

    const response = try client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        .keep_alive = false,
        .headers = .{ .user_agent = .{ .override = "wispterm" } },
        .response_writer = &body.writer,
    });
    if (response.status != .ok) return error.HttpStatus;

    var list = body.toArrayList();
    errdefer list.deinit(allocator);
    if (list.items.len > max_bytes) return error.ResponseTooLarge;
    return list.toOwnedSlice(allocator);
}

test "update_install: download destination is the asset name inside Downloads" {
    const allocator = std.testing.allocator;
    const dest = downloadDestPath(allocator, "wispterm-windows-portable-v0.28.0.zip") catch |err| {
        // Environments without a resolvable Downloads dir cannot exercise this.
        try std.testing.expect(err == error.NoDownloadsPath);
        return;
    };
    defer allocator.free(dest);

    try std.testing.expect(std.fs.path.isAbsolute(dest));
    try std.testing.expect(std.mem.endsWith(u8, dest, "wispterm-windows-portable-v0.28.0.zip"));
    const parent = std.fs.path.dirname(dest) orelse return error.MissingParent;
    try std.testing.expect(std.mem.endsWith(u8, parent, "Downloads"));
}
