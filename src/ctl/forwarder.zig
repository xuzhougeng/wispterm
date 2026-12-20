//! What the loopback control server needs from device control: a way to run
//! a request on a paired device instead of this one, and the list of those
//! devices. Injected like `Control`, so the server has no dependency on the
//! relay link (`remote_link.zig` implements it) and its tests use a fake.
//! Spec: docs/protocols/device-control.md
const std = @import("std");

pub const Forwarder = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Run `line` (one request line, with neither a token nor a `remote`)
        /// on the paired device `remote` and return its reply line, owned by
        /// `allocator` and newline-terminated. Whatever goes wrong on the way
        /// is an error *reply*; the only Zig error is running out of memory.
        forward: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, remote: []const u8, line: []const u8) error{OutOfMemory}![]u8,
        /// The `remotes` result: a JSON object, owned by `allocator`. Null
        /// when the pairings cannot be read.
        list: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) error{OutOfMemory}!?[]u8,
    };

    pub fn forward(self: Forwarder, allocator: std.mem.Allocator, remote: []const u8, line: []const u8) error{OutOfMemory}![]u8 {
        return self.vtable.forward(self.ctx, allocator, remote, line);
    }

    pub fn list(self: Forwarder, allocator: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        return self.vtable.list(self.ctx, allocator);
    }
};
