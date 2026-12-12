const app_io = @import("runtime.zig");
const std = @import("std");
const builtin = @import("builtin");
const platform_update_package = @import("platform/update_package.zig");
const release_package = @import("release_package.zig");

pub const latest_release_api_url = "https://api.github.com/repos/xuzhougeng/wispterm/releases/latest";
pub const latest_release_page_url = "https://github.com/xuzhougeng/wispterm/releases/latest";
pub const repo_url = "https://github.com/xuzhougeng/wispterm";
pub const asset_name_buffer_len = 128;
pub const asset_download_url_buffer_len = 512;
/// "sha256:" + 64 hex digits, as GitHub reports a release asset's digest.
pub const asset_digest_buffer_len = 80;

pub const Order = enum { older, equal, newer, unknown };
pub const State = enum {
    idle,
    checking,
    up_to_date,
    update_available,
    downloading,
    downloaded,
    download_failed,
    failed,
};

pub const ReleasePlatform = release_package.Platform;
pub const ReleasePackage = release_package.Package;

pub const ReleaseAsset = struct {
    name: []const u8,
    download_url: []const u8,
    size: u64 = 0,
    /// GitHub's "digest" for the asset ("sha256:<hex>"), or "" when absent.
    digest: []const u8 = "",
};

pub const ReleaseInfo = struct {
    tag_name: []const u8,
    html_url: []const u8,
    draft: bool,
    prerelease: bool,
    assets: []const ReleaseAsset = &.{},
    owned: bool = true,

    pub fn deinit(self: ReleaseInfo, allocator: std.mem.Allocator) void {
        if (!self.owned) return;
        allocator.free(self.tag_name);
        allocator.free(self.html_url);
        freeAssets(allocator, self.assets);
    }
};

pub const CheckResult = struct {
    state: State,
    latest_version: []const u8 = "",
    release_url: []const u8 = "",
    asset_name: []const u8 = "",
    asset_download_url: []const u8 = "",
    asset_size: u64 = 0,
    asset_digest: []const u8 = "",
};

pub const CheckResultBuffers = struct {
    latest_version: []u8,
    release_url: []u8,
    asset_name: []u8,
    asset_download_url: []u8,
    /// Optional: without room the digest is dropped (the in-place updater
    /// then declines and the manual download flow applies).
    asset_digest: []u8 = &.{},
};

const Semver = struct {
    major: u32,
    minor: u32,
    patch: u32,
};

pub fn compareVersions(current_version: []const u8, latest_version: []const u8) Order {
    const current = parseSemver(current_version) orelse return .unknown;
    const latest = parseSemver(latest_version) orelse return .unknown;

    if (latest.major > current.major) return .newer;
    if (latest.major < current.major) return .older;
    if (latest.minor > current.minor) return .newer;
    if (latest.minor < current.minor) return .older;
    if (latest.patch > current.patch) return .newer;
    if (latest.patch < current.patch) return .older;
    return .equal;
}

fn parseSemver(raw: []const u8) ?Semver {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const version = if (trimmed.len > 0 and (trimmed[0] == 'v' or trimmed[0] == 'V')) trimmed[1..] else trimmed;
    if (version.len == 0) return null;

    var it = std.mem.splitScalar(u8, version, '.');
    const major_s = it.next() orelse return null;
    const minor_s = it.next() orelse return null;
    const patch_s = it.next() orelse return null;
    if (it.next() != null) return null;
    if (major_s.len == 0 or minor_s.len == 0 or patch_s.len == 0) return null;

    return .{
        .major = std.fmt.parseInt(u32, major_s, 10) catch return null,
        .minor = std.fmt.parseInt(u32, minor_s, 10) catch return null,
        .patch = std.fmt.parseInt(u32, patch_s, 10) catch return null,
    };
}

pub fn parseLatestRelease(allocator: std.mem.Allocator, bytes: []const u8) !ReleaseInfo {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();

    const root = parsed.value;
    if (root != .object) return error.InvalidRelease;

    const tag_name = jsonString(root, "tag_name") orelse return error.InvalidRelease;
    const html_url = jsonString(root, "html_url") orelse return error.InvalidRelease;
    const tag_name_owned = try allocator.dupe(u8, tag_name);
    errdefer allocator.free(tag_name_owned);
    const html_url_owned = try allocator.dupe(u8, html_url);
    errdefer allocator.free(html_url_owned);
    const assets_owned = try parseAssets(allocator, root);
    errdefer freeAssets(allocator, assets_owned);

    return .{
        .tag_name = tag_name_owned,
        .html_url = html_url_owned,
        .draft = jsonBool(root, "draft"),
        .prerelease = jsonBool(root, "prerelease"),
        .assets = assets_owned,
        .owned = true,
    };
}

fn jsonString(root: std.json.Value, name: []const u8) ?[]const u8 {
    if (root != .object) return null;
    const value = root.object.get(name) orelse return null;
    if (value != .string or value.string.len == 0) return null;
    return value.string;
}

fn jsonBool(root: std.json.Value, name: []const u8) bool {
    if (root != .object) return false;
    const value = root.object.get(name) orelse return false;
    return if (value == .bool) value.bool else false;
}

fn jsonInt(root: std.json.Value, name: []const u8) u64 {
    if (root != .object) return 0;
    const value = root.object.get(name) orelse return 0;
    return switch (value) {
        .integer => |v| if (v > 0) @intCast(v) else 0,
        else => 0,
    };
}

fn parseAssets(allocator: std.mem.Allocator, root: std.json.Value) ![]const ReleaseAsset {
    if (root != .object) return &.{};
    const value = root.object.get("assets") orelse return &.{};
    if (value != .array) return &.{};

    var out: std.ArrayListUnmanaged(ReleaseAsset) = .empty;
    errdefer {
        for (out.items) |asset| freeAsset(allocator, asset);
        out.deinit(allocator);
    }

    for (value.array.items) |item| {
        if (item != .object) continue;
        const name = jsonString(item, "name") orelse continue;
        const url = jsonString(item, "browser_download_url") orelse continue;
        const name_owned = try allocator.dupe(u8, name);
        errdefer allocator.free(name_owned);
        const url_owned = try allocator.dupe(u8, url);
        errdefer allocator.free(url_owned);
        const digest_owned = try allocator.dupe(u8, jsonString(item, "digest") orelse "");
        errdefer allocator.free(digest_owned);
        try out.append(allocator, .{
            .name = name_owned,
            .download_url = url_owned,
            .size = jsonInt(item, "size"),
            .digest = digest_owned,
        });
    }

    return try out.toOwnedSlice(allocator);
}

fn freeAsset(allocator: std.mem.Allocator, asset: ReleaseAsset) void {
    allocator.free(asset.name);
    allocator.free(asset.download_url);
    allocator.free(asset.digest);
}

fn freeAssets(allocator: std.mem.Allocator, assets: []const ReleaseAsset) void {
    for (assets) |asset| freeAsset(allocator, asset);
    allocator.free(assets);
}

pub fn selectReleaseAsset(release: ReleaseInfo, package: ReleasePackage) ?ReleaseAsset {
    for (release.assets) |asset| {
        if (platform_update_package.matchesAssetName(asset.name, release.tag_name, package)) return asset;
    }
    return null;
}

pub fn evaluateReleaseForPackage(current_version: []const u8, release: ReleaseInfo, package: ReleasePackage) CheckResult {
    if (release.draft or release.prerelease) return .{ .state = .up_to_date };

    return switch (compareVersions(current_version, release.tag_name)) {
        .newer => {
            const asset = selectReleaseAsset(release, package) orelse return .{
                .state = .failed,
                .latest_version = release.tag_name,
                .release_url = release.html_url,
            };
            return .{
                .state = .update_available,
                .latest_version = release.tag_name,
                .release_url = release.html_url,
                .asset_name = asset.name,
                .asset_download_url = asset.download_url,
                .asset_size = asset.size,
                .asset_digest = asset.digest,
            };
        },
        .older, .equal, .unknown => .{ .state = .up_to_date },
    };
}

pub fn formatStatusMessage(buf: []u8, result: CheckResult) ![]const u8 {
    return switch (result.state) {
        .idle => std.mem.print(buf, "", .{}),
        .checking => std.mem.print(buf, "Checking for updates...", .{}),
        .up_to_date => std.mem.print(buf, "WispTerm is up to date", .{}),
        .update_available => std.mem.print(buf, "Update available: {s}", .{result.latest_version}),
        .downloading => std.mem.print(buf, "Downloading update...", .{}),
        .downloaded => std.mem.print(buf, "Saved to Downloads - unzip to update", .{}),
        .download_failed => std.mem.print(buf, "Update download failed", .{}),
        .failed => if (result.latest_version.len > 0 and result.release_url.len > 0)
            std.mem.print(buf, "Manual update available: {s}", .{result.latest_version})
        else
            std.mem.print(buf, "Update check failed", .{}),
    };
}

pub fn copyResult(
    result: CheckResult,
    buffers: CheckResultBuffers,
) CheckResult {
    const latest_version = copyExact(buffers.latest_version, result.latest_version) orelse return .{ .state = .failed };
    const release_url = copyExact(buffers.release_url, result.release_url) orelse return .{ .state = .failed };
    const asset_name = copyExact(buffers.asset_name, result.asset_name) orelse return .{ .state = .failed };
    const asset_download_url = copyExact(buffers.asset_download_url, result.asset_download_url) orelse return .{ .state = .failed };
    const asset_digest = copyExact(buffers.asset_digest, result.asset_digest) orelse "";

    return .{
        .state = result.state,
        .latest_version = latest_version,
        .release_url = release_url,
        .asset_name = asset_name,
        .asset_download_url = asset_download_url,
        .asset_size = result.asset_size,
        .asset_digest = asset_digest,
    };
}

fn copyExact(buf: []u8, value: []const u8) ?[]const u8 {
    if (value.len == 0) return "";
    if (buf.len < value.len) return null;
    @memcpy(buf[0..value.len], value);
    return buf[0..value.len];
}

pub fn fetchLatestReleaseForPackage(
    allocator: std.mem.Allocator,
    current_version: []const u8,
    package: ReleasePackage,
    buffers: CheckResultBuffers,
) CheckResult {
    var client: std.http.Client = .{
        .io = app_io.io(),
        .allocator = allocator,
        .write_buffer_size = 16 * 1024,
    };
    defer client.deinit();

    var body: std.Io.Writer.Allocating = .init(allocator);
    defer body.deinit();

    const response = client.fetch(.{
        .location = .{ .url = latest_release_api_url },
        .method = .GET,
        .keep_alive = false,
        .headers = .{
            .user_agent = .{ .override = "wispterm" },
        },
        .response_writer = &body.writer,
    }) catch return .{ .state = .failed };
    if (response.status != .ok) return .{ .state = .failed };

    var list = body.toArrayList();
    defer list.deinit(allocator);

    const release = parseLatestRelease(allocator, list.items) catch return .{ .state = .failed };
    defer release.deinit(allocator);

    return copyResult(
        evaluateReleaseForPackage(current_version, release, package),
        buffers,
    );
}

test "update_check: compares semantic versions with optional v prefix" {
    try std.testing.expectEqual(Order.equal, compareVersions("0.23.2", "v0.23.2"));
    try std.testing.expectEqual(Order.newer, compareVersions("0.23.2", "v0.23.3"));
    try std.testing.expectEqual(Order.older, compareVersions("0.24.0", "v0.23.9"));
}

test "update_check: malformed versions are unknown" {
    try std.testing.expectEqual(Order.unknown, compareVersions("0.23.2-dev", "v0.23.3"));
    try std.testing.expectEqual(Order.unknown, compareVersions("0.23.2", "latest"));
}

test "update_check: parses latest release json" {
    const json =
        \\{"tag_name":"v0.23.3","html_url":"https://github.com/xuzhougeng/wispterm/releases/tag/v0.23.3","draft":false,"prerelease":false}
    ;
    const release = try parseLatestRelease(std.testing.allocator, json);
    defer release.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("v0.23.3", release.tag_name);
    try std.testing.expectEqualStrings("https://github.com/xuzhougeng/wispterm/releases/tag/v0.23.3", release.html_url);
    try std.testing.expect(!release.draft);
    try std.testing.expect(!release.prerelease);
}

test "update_check: decides when update is available" {
    const package = platform_update_package.packageForScenario(.baseline);
    var asset_name_buf: [asset_name_buffer_len]u8 = undefined;
    const asset_name = try platform_update_package.assetName("v0.23.3", package, &asset_name_buf);

    const release = ReleaseInfo{
        .tag_name = "v0.23.3",
        .html_url = "https://github.com/xuzhougeng/wispterm/releases/tag/v0.23.3",
        .draft = false,
        .prerelease = false,
        .assets = &.{
            .{
                .name = asset_name,
                .download_url = "https://example.test/portable.zip",
                .size = 1234,
            },
        },
        .owned = false,
    };
    const result = evaluateReleaseForPackage("0.23.2", release, package);
    try std.testing.expectEqual(State.update_available, result.state);
}

test "update_check: formats update messages" {
    var buf: [96]u8 = undefined;
    const msg = try formatStatusMessage(&buf, .{
        .state = .update_available,
        .latest_version = "v0.23.3",
        .release_url = "https://github.com/xuzhougeng/wispterm/releases/tag/v0.23.3",
    });
    try std.testing.expectEqualStrings("Update available: v0.23.3", msg);
}

test "update_check: manual failure message is stable" {
    var buf: [96]u8 = undefined;
    const msg = try formatStatusMessage(&buf, .{ .state = .failed });
    try std.testing.expectEqualStrings("Update check failed", msg);
}

test "update_check: download failure message is distinct from check failure" {
    var buf: [96]u8 = undefined;
    const msg = try formatStatusMessage(&buf, .{ .state = .download_failed });
    try std.testing.expectEqualStrings("Update download failed", msg);
}

test "update_check: downloaded message points at Downloads" {
    var buf: [96]u8 = undefined;
    const msg = try formatStatusMessage(&buf, .{ .state = .downloaded });
    try std.testing.expectEqualStrings("Saved to Downloads - unzip to update", msg);
}

test "update_check: copies result strings into caller buffers" {
    var version_buf: [16]u8 = undefined;
    var url_buf: [96]u8 = undefined;
    var asset_name_buf: [128]u8 = undefined;
    var asset_url_buf: [512]u8 = undefined;
    const copied = copyResult(.{
        .state = .update_available,
        .latest_version = "v0.23.3",
        .release_url = "https://github.com/xuzhougeng/wispterm/releases/tag/v0.23.3",
        .asset_name = "selected-update.zip",
        .asset_download_url = "https://example.test/portable.zip",
        .asset_size = 1234,
    }, .{
        .latest_version = &version_buf,
        .release_url = &url_buf,
        .asset_name = &asset_name_buf,
        .asset_download_url = &asset_url_buf,
    });

    try std.testing.expectEqual(State.update_available, copied.state);
    try std.testing.expectEqualStrings("v0.23.3", copied.latest_version);
    try std.testing.expectEqualStrings("https://github.com/xuzhougeng/wispterm/releases/tag/v0.23.3", copied.release_url);
    try std.testing.expectEqualStrings("selected-update.zip", copied.asset_name);
    try std.testing.expectEqualStrings("https://example.test/portable.zip", copied.asset_download_url);
    try std.testing.expectEqual(@as(u64, 1234), copied.asset_size);
}

test "update_check: copy result fails when asset buffers are too small" {
    var version_buf: [16]u8 = undefined;
    var url_buf: [96]u8 = undefined;
    var asset_name_buf: [8]u8 = undefined;
    var asset_url_buf: [12]u8 = undefined;
    const copied = copyResult(.{
        .state = .update_available,
        .latest_version = "v0.23.3",
        .release_url = "https://github.com/xuzhougeng/wispterm/releases/tag/v0.23.3",
        .asset_name = "selected-update.zip",
        .asset_download_url = "https://example.test/portable.zip",
        .asset_size = 1234,
    }, .{
        .latest_version = &version_buf,
        .release_url = &url_buf,
        .asset_name = &asset_name_buf,
        .asset_download_url = &asset_url_buf,
    });

    try std.testing.expectEqual(State.failed, copied.state);
    try std.testing.expectEqualStrings("", copied.asset_name);
    try std.testing.expectEqualStrings("", copied.asset_download_url);
    try std.testing.expectEqual(@as(u64, 0), copied.asset_size);
}

test "update_check: selects supported Windows portable assets" {
    const tag_name = "v0.28.0";
    var portable_name_buf: [asset_name_buffer_len]u8 = undefined;
    var compat_name_buf: [asset_name_buffer_len]u8 = undefined;
    var opengl_name_buf: [asset_name_buffer_len]u8 = undefined;
    const portable_package = platform_update_package.packageForScenario(.baseline);
    const compat_package = platform_update_package.packageForScenario(.compat);
    const opengl_package = platform_update_package.packageForScenario(.opengl);
    const portable_name = try platform_update_package.assetName(tag_name, portable_package, &portable_name_buf);
    const compat_name = try platform_update_package.assetName(tag_name, compat_package, &compat_name_buf);
    const opengl_name = try platform_update_package.assetName(tag_name, opengl_package, &opengl_name_buf);

    const json = try std.testing.allocator.print(
        \\{{
        \\  "tag_name":"{s}",
        \\  "html_url":"https://github.com/xuzhougeng/wispterm/releases/tag/{s}",
        \\  "draft":false,
        \\  "prerelease":false,
        \\  "assets":[
        \\    {{"name":"{s}","browser_download_url":"https://example.test/portable.zip","size":11,"digest":"sha256:ab12"}},
        \\    {{"name":"{s}","browser_download_url":"https://example.test/compat.zip","size":22}},
        \\    {{"name":"{s}","browser_download_url":"https://example.test/opengl.zip","size":33}}
        \\  ]
        \\}}
    , .{
        tag_name,
        tag_name,
        portable_name,
        compat_name,
        opengl_name,
    });
    defer std.testing.allocator.free(json);

    const release = try parseLatestRelease(std.testing.allocator, json);
    defer release.deinit(std.testing.allocator);

    const normal = selectReleaseAsset(release, portable_package) orelse return error.ExpectedAsset;
    try std.testing.expectEqualStrings(portable_name, normal.name);
    try std.testing.expectEqualStrings("https://example.test/portable.zip", normal.download_url);
    try std.testing.expectEqual(@as(u64, 11), normal.size);
    try std.testing.expectEqualStrings("sha256:ab12", normal.digest);
    const evaluated = evaluateReleaseForPackage("0.27.0", release, portable_package);
    try std.testing.expectEqualStrings("sha256:ab12", evaluated.asset_digest);

    const compat = selectReleaseAsset(release, compat_package) orelse return error.ExpectedAsset;
    try std.testing.expectEqualStrings(compat_name, compat.name);
    try std.testing.expectEqualStrings("https://example.test/compat.zip", compat.download_url);
    try std.testing.expectEqual(@as(u64, 22), compat.size);
    try std.testing.expectEqualStrings("", compat.digest);

    const opengl = selectReleaseAsset(release, opengl_package) orelse return error.ExpectedAsset;
    try std.testing.expectEqualStrings(opengl_name, opengl.name);
    try std.testing.expectEqualStrings("https://example.test/opengl.zip", opengl.download_url);
    try std.testing.expectEqual(@as(u64, 33), opengl.size);
}

test "update_check: selects macOS DMG asset for macOS package" {
    const package = ReleasePackage{ .platform = .macos };
    const expected_name, const expected_url = switch (builtin.cpu.arch) {
        .aarch64 => .{
            "wispterm-macos-aarch64-v1.28.0.dmg",
            "https://example.test/wispterm-macos-aarch64-v1.28.0.dmg",
        },
        .x86_64 => .{
            "wispterm-macos-x86_64-v1.28.0.dmg",
            "https://example.test/wispterm-macos-x86_64-v1.28.0.dmg",
        },
        else => return error.SkipZigTest,
    };

    const json =
        \\{"tag_name":"v1.28.0","html_url":"https://github.com/xuzhougeng/wispterm/releases/tag/v1.28.0","draft":false,"prerelease":false,"assets":[
        \\  {"name":"wispterm-macos-v1.28.0.dmg","browser_download_url":"https://example.test/wispterm-macos-v1.28.0.dmg","size":1000},
        \\  {"name":"wispterm-macos-aarch64-v1.28.0.dmg","browser_download_url":"https://example.test/wispterm-macos-aarch64-v1.28.0.dmg","size":2000},
        \\  {"name":"wispterm-macos-x86_64-v1.28.0.dmg","browser_download_url":"https://example.test/wispterm-macos-x86_64-v1.28.0.dmg","size":3000}
        \\]}
    ;
    const release = try parseLatestRelease(std.testing.allocator, json);
    defer release.deinit(std.testing.allocator);

    const result = evaluateReleaseForPackage("1.27.0", release, package);
    try std.testing.expectEqual(State.update_available, result.state);
    try std.testing.expectEqualStrings(expected_name, result.asset_name);
    try std.testing.expectEqualStrings(expected_url, result.asset_download_url);
}

test "update_check: selects the published Linux x86_64 AppImage asset" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;

    const json =
        \\{
        \\  "tag_name":"v1.33.1",
        \\  "html_url":"https://github.com/xuzhougeng/wispterm/releases/tag/v1.33.1",
        \\  "draft":false,
        \\  "prerelease":false,
        \\  "assets":[
        \\    {"name":"wispterm-linux-v1.33.1.AppImage","browser_download_url":"https://example.test/generic.AppImage","size":11},
        \\    {"name":"WispTerm-1.33.1-aarch64.AppImage","browser_download_url":"https://example.test/arm64.AppImage","size":22},
        \\    {"name":"WispTerm-1.33.1-x86_64.AppImage","browser_download_url":"https://example.test/x86_64.AppImage","size":33}
        \\  ]
        \\}
    ;

    const release = try parseLatestRelease(std.testing.allocator, json);
    defer release.deinit(std.testing.allocator);

    const package = ReleasePackage{ .platform = .linux };
    const result = evaluateReleaseForPackage("1.33.0", release, package);
    try std.testing.expectEqual(State.update_available, result.state);
    try std.testing.expectEqualStrings("WispTerm-1.33.1-x86_64.AppImage", result.asset_name);
    try std.testing.expectEqualStrings("https://example.test/x86_64.AppImage", result.asset_download_url);
    try std.testing.expectEqual(@as(u64, 33), result.asset_size);
}

test "update_check: update result includes selected asset fields" {
    const package = platform_update_package.packageForScenario(.compat);
    var asset_name_buf: [asset_name_buffer_len]u8 = undefined;
    const asset_name = try platform_update_package.assetName("v0.28.0", package, &asset_name_buf);

    const release = ReleaseInfo{
        .tag_name = "v0.28.0",
        .html_url = "https://github.com/xuzhougeng/wispterm/releases/tag/v0.28.0",
        .draft = false,
        .prerelease = false,
        .assets = &.{
            .{
                .name = asset_name,
                .download_url = "https://example.test/required-extra.zip",
                .size = 1234,
            },
        },
        .owned = false,
    };

    const result = evaluateReleaseForPackage("0.27.2", release, package);
    try std.testing.expectEqual(State.update_available, result.state);
    try std.testing.expectEqualStrings("v0.28.0", result.latest_version);
    try std.testing.expectEqualStrings(asset_name, result.asset_name);
    try std.testing.expectEqualStrings("https://example.test/required-extra.zip", result.asset_download_url);
    try std.testing.expectEqual(@as(u64, 1234), result.asset_size);
}

test "update_check: missing matching asset fails instead of changing flavor" {
    const available_package = platform_update_package.packageForScenario(.baseline);
    const requested_package = platform_update_package.packageForScenario(.compat);
    var asset_name_buf: [asset_name_buffer_len]u8 = undefined;
    const asset_name = try platform_update_package.assetName("v0.28.0", available_package, &asset_name_buf);

    const release = ReleaseInfo{
        .tag_name = "v0.28.0",
        .html_url = "https://github.com/xuzhougeng/wispterm/releases/tag/v0.28.0",
        .draft = false,
        .prerelease = false,
        .assets = &.{
            .{
                .name = asset_name,
                .download_url = "https://example.test/portable.zip",
                .size = 1234,
            },
        },
        .owned = false,
    };

    const result = evaluateReleaseForPackage("0.27.2", release, requested_package);
    try std.testing.expectEqual(State.failed, result.state);
    try std.testing.expectEqualStrings("v0.28.0", result.latest_version);
    try std.testing.expectEqualStrings("https://github.com/xuzhougeng/wispterm/releases/tag/v0.28.0", result.release_url);
    try std.testing.expectEqualStrings("", result.asset_name);
    try std.testing.expectEqualStrings("", result.asset_download_url);
}
