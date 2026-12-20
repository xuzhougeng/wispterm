//! Process services shared by the desktop host and CLI entry points.
//! Like Ghostty's global.io(), tests use the runner's services directly.
//! The host installs these once, before starting any worker threads.
const std = @import("std");
const builtin = @import("builtin");

var process: std.process.Init = undefined;

pub fn init(context: std.process.Init) void {
    process = context;
}

pub fn io() std.Io {
    return if (builtin.is_test) std.testing.io else process.io;
}

pub fn environ() std.process.Environ {
    return if (builtin.is_test) std.testing.environ else process.minimal.environ;
}

pub fn args() std.process.Args {
    return if (builtin.is_test) .{ .vector = &.{} } else process.minimal.args;
}

pub fn milliTimestamp() i64 {
    return std.Io.Timestamp.now(io(), .real).toMilliseconds();
}

/// Nanoseconds on a clock that only moves forward, for measuring and timeouts.
pub fn monotonicNanos() u64 {
    return @intCast(std.Io.Timestamp.now(io(), .awake).toNanoseconds());
}

/// Fill `buf` with random bytes fit for keys and nonces.
pub fn randomBytes(buf: []u8) void {
    io().randomSecure(buf) catch io().random(buf);
}

pub fn sleep(ns: u64) void {
    std.Io.sleep(io(), .fromNanoseconds(ns), .awake) catch {};
}

/// The UI and PTY threads use blocking, non-cancellable critical sections.
pub const Mutex = struct {
    inner: std.Io.Mutex = .init,

    pub fn lock(self: *Mutex) void {
        self.inner.lockUncancelable(io());
    }

    pub fn tryLock(self: *Mutex) bool {
        return self.inner.tryLock();
    }

    pub fn unlock(self: *Mutex) void {
        self.inner.unlock(io());
    }
};

fn timeout(ns: u64) std.Io.Timeout {
    return .{ .duration = .{ .raw = .fromNanoseconds(ns), .clock = .awake } };
}

pub const Condition = struct {
    inner: std.Io.Condition = .init,

    pub fn wait(self: *Condition, mutex: *Mutex) void {
        self.inner.waitUncancelable(io(), &mutex.inner);
    }

    pub fn timedWait(self: *Condition, mutex: *Mutex, ns: u64) error{Timeout}!void {
        self.inner.waitTimeout(io(), &mutex.inner, timeout(ns)) catch return error.Timeout;
    }

    pub fn signal(self: *Condition) void {
        self.inner.signal(io());
    }

    pub fn broadcast(self: *Condition) void {
        self.inner.broadcast(io());
    }
};

pub const ResetEvent = struct {
    inner: std.Io.Event = .unset,

    pub fn wait(self: *ResetEvent) void {
        self.inner.waitUncancelable(io());
    }

    pub fn set(self: *ResetEvent) void {
        self.inner.set(io());
    }

    pub fn timedWait(self: *ResetEvent, ns: u64) error{Timeout}!void {
        self.inner.waitTimeout(io(), timeout(ns)) catch return error.Timeout;
    }
};

/// Stream reads on files and pipes return zero for EOF to the existing
/// bounded read loops. Do not seek on a pipe.
pub fn read(file: std.Io.File, buffer: []u8) !usize {
    return file.readStreaming(io(), &.{buffer}) catch |err| switch (err) {
        error.EndOfStream => 0,
        else => return err,
    };
}

pub fn readToEndAlloc(file: std.Io.File, allocator: std.mem.Allocator, max_bytes: usize) ![]u8 {
    var buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(io(), &buf);
    return reader.interface.allocRemaining(allocator, .limited(max_bytes)) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        error.StreamTooLong => return error.FileTooBig,
        else => return err,
    };
}

pub const Timer = struct {
    since: std.Io.Timestamp,

    pub fn start() Timer {
        return .{ .since = .now(io(), .awake) };
    }

    pub fn read(self: Timer) u64 {
        return @intCast(self.since.untilNow(io(), .awake).toNanoseconds());
    }
};

pub fn permissions(mode: u32) std.Io.File.Permissions {
    return if (builtin.os.tag == .windows) .default_file else .fromMode(@intCast(mode));
}

pub fn currentPath(buffer: []u8) ![]u8 {
    return buffer[0..try std.process.currentPath(io(), buffer)];
}

pub fn executableDirPath(buffer: []u8) ![]u8 {
    return buffer[0..try std.process.executableDirPath(io(), buffer)];
}

pub fn connectTcp(host: []const u8, port: u16) !std.Io.net.Stream {
    if (std.Io.net.IpAddress.parse(host, port)) |addr| {
        return addr.connect(io(), .{ .mode = .stream });
    } else |_| {}
    const name = try std.Io.net.HostName.init(host);
    return name.connect(io(), port, .{ .mode = .stream });
}
