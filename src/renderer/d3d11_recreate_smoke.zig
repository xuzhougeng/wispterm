//! Opt-in D3D11 device-recreate recovery smoke.
//!
//! Enable with `WISPTERM_D3D11_RECREATE_SMOKE=1`. The normal render loop asks
//! the D3D11 backend to latch a recreate-class recovery request exactly once;
//! AppWindow then exercises the same recovery path used after device-loss
//! diagnostics.

const app_io = @import("../runtime.zig");
const std = @import("std");

const auto_dry_run_smoke = @import("d3d11_auto_dry_run_smoke.zig");
const fallback_marker_smoke = @import("d3d11_fallback_marker_smoke.zig");
const gpu = @import("gpu/gpu.zig");
const render_diagnostics = @import("../render_diagnostics.zig");

const ENV_NAME = "WISPTERM_D3D11_RECREATE_SMOKE";
const FAILURE_ENV_NAME = "WISPTERM_D3D11_RECREATE_FAILURE_SMOKE";

threadlocal var checked_env = false;
threadlocal var enabled_cache = false;
threadlocal var checked_failure_env = false;
threadlocal var failure_enabled_cache = false;
threadlocal var fired = false;

fn parseEnabledValue(value: []const u8) bool {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    return std.mem.eql(u8, trimmed, "1") or
        std.ascii.eqlIgnoreCase(trimmed, "true") or
        std.ascii.eqlIgnoreCase(trimmed, "yes") or
        std.ascii.eqlIgnoreCase(trimmed, "on");
}

fn enabled() bool {
    if (comptime gpu.active != .d3d11) return false;
    if (checked_env) return enabled_cache;
    checked_env = true;

    const value = app_io.environ().getAlloc(std.heap.page_allocator, ENV_NAME) catch {
        enabled_cache = false;
        return enabled_cache;
    };
    defer std.heap.page_allocator.free(value);

    enabled_cache = parseEnabledValue(value);
    return enabled_cache;
}

fn failureEnabled() bool {
    if (comptime gpu.active != .d3d11) return false;
    if (checked_failure_env) return failure_enabled_cache;
    checked_failure_env = true;

    const value = app_io.environ().getAlloc(std.heap.page_allocator, FAILURE_ENV_NAME) catch {
        failure_enabled_cache = false;
        return failure_enabled_cache;
    };
    defer std.heap.page_allocator.free(value);

    failure_enabled_cache = parseEnabledValue(value);
    return failure_enabled_cache;
}

pub fn maybeRequest() void {
    if (comptime gpu.active != .d3d11) return;
    auto_dry_run_smoke.maybeRun();
    fallback_marker_smoke.maybeRun();
    if (!(enabled() or failureEnabled()) or fired) return;
    fired = true;
    if (failureEnabled()) {
        if (gpu.Context.requestFailedDeviceRecreateForSmoke()) {
            render_diagnostics.log("d3d11-recreate-failure-smoke requested failed device recreate", .{});
        } else {
            render_diagnostics.log("d3d11-recreate-failure-smoke request skipped backend_unavailable=true", .{});
        }
    } else if (gpu.Context.requestDeviceRecreateForSmoke()) {
        render_diagnostics.log("d3d11-recreate-smoke requested device recreate", .{});
    } else {
        render_diagnostics.log("d3d11-recreate-smoke request skipped backend_unavailable=true", .{});
    }
}

test "D3D11 recreate smoke env parser accepts truthy values" {
    try std.testing.expect(parseEnabledValue("1"));
    try std.testing.expect(parseEnabledValue("true"));
    try std.testing.expect(parseEnabledValue("YES"));
    try std.testing.expect(parseEnabledValue("on"));
}

test "D3D11 recreate smoke env parser rejects falsey values" {
    try std.testing.expect(!parseEnabledValue(""));
    try std.testing.expect(!parseEnabledValue("0"));
    try std.testing.expect(!parseEnabledValue("false"));
    try std.testing.expect(!parseEnabledValue("off"));
}
