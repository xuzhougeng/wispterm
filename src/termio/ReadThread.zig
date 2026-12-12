/// Blocking PTY reader thread.
///
/// Runs a tight blocking read loop on the PTY output stream, processing VT
/// data under the render lock.
///
/// This is critical for resize: some PTY backends emit a redraw when the grid
/// size changes. The pending read on this thread keeps output draining while
/// the writer thread applies the resize.
///
/// Shutdown is delegated to the platform PTY backend.
const app_io = @import("../runtime.zig");
const std = @import("std");
const Command = @import("../Command.zig");
const Surface = @import("../Surface.zig");
const window_backend = @import("../platform/window_backend.zig");
const read_coalesce = @import("read_coalesce.zig");

/// Large reads keep the per-chunk overhead (render-lock acquisition, VT parse
/// setup, OSC/agent scans, UI wakeup) off the hot path during output floods:
/// fewer, bigger chunks instead of thousands of 4KB ones. Both PTY backends
/// accept arbitrary buffer sizes.
const READ_BUF_SIZE = 64 * 1024;

/// After PTY EOF/EIO, retry waitpid this long so a single WNOHANG cannot
/// leave a defunct child. Short enough that a process which closed the
/// slave and kept running cannot hang the reader thread.
const CHILD_REAP_TIMEOUT_MS: u64 = 250;

pub fn threadMain(surface: *Surface) void {
    defer surface.markStopped();

    var buf: [READ_BUF_SIZE]u8 = undefined;
    var resize_pending: std.ArrayListUnmanaged(u8) = .empty;
    defer resize_pending.deinit(surface.allocator);
    var output_pending: std.ArrayListUnmanaged(u8) = .empty;
    defer output_pending.deinit(surface.allocator);

    while (!surface.exited.load(.acquire)) {
        const bytes_read = surface.pty.readOutput(&buf) catch |err| {
            switch (handleReadError(surface, err)) {
                .retry => continue,
                .stop => return,
            }
        };
        if (bytes_read == 0) {
            if (!surface.exited.load(.acquire)) {
                surface.markExited(.eof, surface.command.waitUntilReaped(CHILD_REAP_TIMEOUT_MS));
            }
            return;
        }

        const data = buf[0..bytes_read];
        if (surface.remote_hub) |hub| {
            hub.sendOutput(surface.remote_id[0..], data);
        }

        if (surface.resize_in_progress.load(.acquire)) {
            resize_pending.appendSlice(surface.allocator, data) catch {
                resize_pending.clearRetainingCapacity();
            };
            drainResizeOutput(surface, &resize_pending, &buf);
            if (resize_pending.items.len == 0) continue;
            processOutput(surface, resize_pending.items);
            resize_pending.clearRetainingCapacity();
            if (markExitedIfProcessEndedAfterOutput(surface)) return;
            continue;
        }

        if (resize_pending.items.len > 0) {
            resize_pending.appendSlice(surface.allocator, data) catch {
                processOutput(surface, resize_pending.items);
                resize_pending.clearRetainingCapacity();
                processOutputCoalesced(surface, data, &output_pending, &buf);
                if (markExitedIfProcessEndedAfterOutput(surface)) return;
                continue;
            };
            processOutput(surface, resize_pending.items);
            resize_pending.clearRetainingCapacity();
            if (markExitedIfProcessEndedAfterOutput(surface)) return;
        } else {
            processOutputCoalesced(surface, data, &output_pending, &buf);
            if (markExitedIfProcessEndedAfterOutput(surface)) return;
        }
    }
}

fn drainResizeOutput(
    surface: *Surface,
    pending: *std.ArrayListUnmanaged(u8),
    scratch: *[READ_BUF_SIZE]u8,
) void {
    while (surface.resize_in_progress.load(.acquire) and !surface.exited.load(.acquire)) {
        const available = surface.pty.outputAvailable() orelse return;

        if (available == 0) {
            app_io.sleep(std.time.ns_per_ms);
            continue;
        }

        const to_read = @min(available, scratch.len);
        const bytes_read = surface.pty.readOutput(scratch[0..to_read]) catch |err| switch (handleReadError(surface, err)) {
            .retry => continue,
            .stop => return,
        };

        if (bytes_read == 0) {
            if (!surface.exited.load(.acquire)) {
                surface.markExited(.eof, surface.command.waitUntilReaped(CHILD_REAP_TIMEOUT_MS));
            }
            return;
        }

        const data = scratch[0..bytes_read];
        if (surface.remote_hub) |hub| {
            hub.sendOutput(surface.remote_id[0..], data);
        }
        pending.appendSlice(surface.allocator, data) catch {
            pending.clearRetainingCapacity();
            return;
        };
    }
}

fn processOutputCoalesced(
    surface: *Surface,
    first: []const u8,
    pending: *std.ArrayListUnmanaged(u8),
    scratch: *[READ_BUF_SIZE]u8,
) void {
    if (first.len == 0) return;

    pending.clearRetainingCapacity();
    pending.appendSlice(surface.allocator, first) catch {
        processOutput(surface, first);
        return;
    };

    drainAvailableOutput(surface, pending, scratch);
    processOutput(surface, pending.items);
}

fn drainAvailableOutput(
    surface: *Surface,
    pending: *std.ArrayListUnmanaged(u8),
    scratch: *[READ_BUF_SIZE]u8,
) void {
    while (!surface.exited.load(.acquire)) {
        const available = surface.pty.outputAvailable() orelse return;
        const to_read = read_coalesce.nextDrainLen(available, scratch.len, pending.items.len);
        if (to_read == 0) return;

        const bytes_read = surface.pty.readOutput(scratch[0..to_read]) catch |err| switch (handleReadError(surface, err)) {
            .retry => continue,
            .stop => return,
        };
        if (bytes_read == 0) {
            if (!surface.exited.load(.acquire)) {
                surface.markExited(.eof, surface.command.waitUntilReaped(CHILD_REAP_TIMEOUT_MS));
            }
            return;
        }

        const data = scratch[0..bytes_read];
        if (surface.remote_hub) |hub| {
            hub.sendOutput(surface.remote_id[0..], data);
        }
        pending.appendSlice(surface.allocator, data) catch {
            processOutput(surface, pending.items);
            pending.clearRetainingCapacity();
            processOutput(surface, data);
            return;
        };
    }
}

fn processOutput(surface: *Surface, data: []const u8) void {
    if (data.len == 0) return;

    surface.render_state.mutex.lock();
    defer surface.render_state.mutex.unlock();

    surface.resetOscBatch();
    surface.feedVtWithWispTermImageFallback(data);
    surface.scanForOscTitle(data);
    // One wakeup per UI consume cycle is enough — the render loop drains all
    // pending output on a single frame; per-chunk posts only flood the
    // platform event queue during output bursts. The exception is the chunk
    // that ends a synchronized frame (mode 2026): dirty is already set by
    // then — by the mode change itself, or latched since the render loop
    // deferred the frame — so the frame end has to post the wakeup, or the
    // finished frame waits for the loop's idle timeout.
    const first_dirty = surface.markOutputDirty();
    const frame_ended = surface.takeSynchronizedFrameEndedLocked();
    if (first_dirty or frame_ended) window_backend.postWakeup();
}

const ExitAfterOutput = struct {
    available: ?usize,
    status: ?Command.Exit,
};

fn shouldMarkExitedAfterOutput(sample: ExitAfterOutput) bool {
    return sample.available != null and sample.available.? == 0 and sample.status != null;
}

fn markExitedIfProcessEndedAfterOutput(surface: *Surface) bool {
    const available = surface.pty.outputAvailable();
    if (available == null or available.? != 0) return false;

    const status = surface.pollExitStatus() orelse return false;
    if (!shouldMarkExitedAfterOutput(.{ .available = available, .status = status })) return false;

    surface.markExited(.eof, status);
    return true;
}

const ReadErrorAction = enum { retry, stop };

fn handleReadError(surface: *Surface, err: anyerror) ReadErrorAction {
    if (err == error.ReadInterrupted) {
        return if (surface.exited.load(.acquire)) .stop else .retry;
    }

    if (surface.exited.load(.acquire)) return .stop;

    if (err == error.BrokenPipe) {
        surface.markExited(.broken_pipe, surface.command.waitUntilReaped(CHILD_REAP_TIMEOUT_MS));
        return .stop;
    }

    surface.failIo(.pty_read, err);
    return .stop;
}

test "read thread marks process exit after drained output only" {
    try std.testing.expect(shouldMarkExitedAfterOutput(.{ .available = 0, .status = Command.Exit{ .exited = 0 } }));
    try std.testing.expect(!shouldMarkExitedAfterOutput(.{ .available = 12, .status = Command.Exit{ .exited = 0 } }));
    try std.testing.expect(!shouldMarkExitedAfterOutput(.{ .available = 0, .status = null }));
    try std.testing.expect(!shouldMarkExitedAfterOutput(.{ .available = null, .status = Command.Exit{ .exited = 0 } }));
}
