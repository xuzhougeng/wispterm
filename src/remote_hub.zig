//! WispTerm Remote message hub: the single producer of relay-format messages
//! (`layout`, `output-bytes`, `open-ai-agent-result`) and the single consumer
//! of relay-format commands (`input-bytes`, `open-ai-agent`), independent of
//! how the bytes travel.
//!
//! Surfaces register as sinks here and publish PTY output with their stable
//! surface id. Transports (the public relay client in `remote_client.zig`, the
//! LAN message channel in `lan_stream.zig`) attach with `addTransport` and get
//! every outbound message; they hand inbound messages to
//! `handleIncomingMessage`. The hub never blocks on the network: a transport's
//! `send_fn` must only enqueue (or drop) and must not call back into the hub.
//!
//! Output and layouts go only to transports with someone at the other end. The
//! LAN channel always has; the relay says so with a `viewers` message, which
//! the relay client passes on through `setWatched`.
//!
//! Device control (`ctl-*` frames, `remote/README.md` "Device control") is a
//! separate lane through the same hub. Only a transport that says it carries
//! control frames takes part: the relay client does, the LAN channel to the
//! phone app does not, so a sealed control frame is never broadcast to a
//! viewer and a viewer cannot inject one. The hub does not read these frames;
//! it hands them to the one registered handler (`ctl/remote_host.zig`).
//!
//! Message formats match `remote/README.md` "Relay Messages" byte-for-byte.

const app_io = @import("runtime.zig");
const std = @import("std");

var next_surface_counter = std.atomic.Value(u64).init(1);

pub const SurfaceWriteFn = *const fn (ctx: *anyopaque, data: []const u8) void;
pub const AiAgentOpenStatus = enum {
    opened,
    no_profile,
    failed,
};
pub const AiAgentOpenFn = *const fn (ctx: *anyopaque, request_id: []const u8) void;
pub const TransportSendFn = *const fn (ctx: *anyopaque, message: []const u8) void;

/// Queue one device-control frame. Unlike `TransportSendFn` it reports
/// failure: a control response is several frames, and the sender has to know
/// when one of them did not get out.
pub const CtlSendFn = *const fn (ctx: *anyopaque, message: []const u8) bool;

pub const CtlEvent = union(enum) {
    /// One `ctl-*` frame from a control-capable transport. Borrowed: copy it
    /// before returning.
    message: []const u8,
    /// The transport lost its connection. Every control session that ran over
    /// it is gone, whatever its controller believes.
    link_down,
};

/// Called with the hub locked, on the transport's receive thread: it must
/// only enqueue, and must not call back into the hub.
pub const CtlHandlerFn = *const fn (ctx: *anyopaque, event: CtlEvent) void;

const SurfaceSink = struct {
    id: [16]u8,
    ctx: *anyopaque,
    write_fn: SurfaceWriteFn,
};

/// Whether a transport is sent output and layouts.
const Watch = enum {
    watched,
    unwatched,
    /// Watched again. The other end missed everything in between, so the next
    /// thing it gets is a layout, marked `resync`.
    resuming,
};

pub const Transport = struct {
    ctx: *anyopaque,
    send_fn: TransportSendFn,
    /// Set by a transport that carries device-control frames; null keeps
    /// every control frame away from it.
    ctl_send_fn: ?CtlSendFn = null,
    watch: Watch = .watched,
};

pub const Hub = struct {
    allocator: std.mem.Allocator,
    mutex: app_io.Mutex = .{},
    surface_sinks: std.ArrayListUnmanaged(SurfaceSink) = .empty,
    transports: std.ArrayListUnmanaged(Transport) = .empty,
    ai_agent_open_ctx: ?*anyopaque = null,
    ai_agent_open_fn: ?AiAgentOpenFn = null,
    ctl_handler_ctx: ?*anyopaque = null,
    ctl_handler_fn: ?CtlHandlerFn = null,
    /// Null when none was sent, or when nobody watched and it is out of date.
    last_layout: ?[]u8 = null,
    /// Wakes the main loop, which builds the layouts.
    layout_owed_fn: ?*const fn () void = null,

    pub fn create(allocator: std.mem.Allocator) !*Hub {
        const hub = try allocator.create(Hub);
        hub.* = .{ .allocator = allocator };
        return hub;
    }

    pub fn init(allocator: std.mem.Allocator) Hub {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Hub) void {
        self.mutex.lock();
        self.surface_sinks.deinit(self.allocator);
        self.transports.deinit(self.allocator);
        if (self.last_layout) |layout| self.allocator.free(layout);
        self.last_layout = null;
        self.mutex.unlock();
    }

    pub fn destroy(self: *Hub) void {
        const allocator = self.allocator;
        self.deinit();
        allocator.destroy(self);
    }

    // ---- transports -------------------------------------------------------

    pub fn addTransport(self: *Hub, ctx: *anyopaque, send_fn: TransportSendFn) void {
        self.putTransport(.{ .ctx = ctx, .send_fn = send_fn });
    }

    /// A transport that also carries device-control frames.
    pub fn addCtlTransport(self: *Hub, ctx: *anyopaque, send_fn: TransportSendFn, ctl_send_fn: CtlSendFn) void {
        self.putTransport(.{ .ctx = ctx, .send_fn = send_fn, .ctl_send_fn = ctl_send_fn });
    }

    fn putTransport(self: *Hub, transport: Transport) void {
        defer self.wakeIfLayoutOwed();
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.transports.items) |*t| {
            if (t.ctx == transport.ctx) {
                t.* = transport;
                return;
            }
        }
        self.transports.append(self.allocator, transport) catch {};
    }

    /// After this returns the hub never calls `ctx` again, so the transport
    /// may free itself.
    pub fn removeTransport(self: *Hub, ctx: *anyopaque) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.transports.items, 0..) |t, i| {
            if (t.ctx == ctx) {
                _ = self.transports.swapRemove(i);
                return;
            }
        }
    }

    pub fn transportCount(self: *Hub) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.transports.items.len;
    }

    /// Whether anyone is at the other end of the transport `ctx`; output and
    /// layouts stay away from it while nobody is. True when it was unwatched
    /// before and now is owed a layout. Never blocks on the network.
    pub fn setWatched(self: *Hub, ctx: *anyopaque, watched: bool) bool {
        defer self.wakeIfLayoutOwed();
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.transports.items) |*t| {
            if (t.ctx != ctx) continue;
            if (watched) {
                if (t.watch != .unwatched) return false;
                t.watch = .resuming;
                return true;
            }
            t.watch = .unwatched;
            // Nobody keeps the last layout current any more.
            if (!self.isWatchedLocked()) self.forgetLayoutLocked();
            return false;
        }
        return false;
    }

    /// Whether a layout has a taker. Also true without any transport: the
    /// layout is then kept for the first one.
    pub fn wantsLayout(self: *Hub) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.transports.items.len == 0 or self.isWatchedLocked();
    }

    /// Whether a transport waits for a layout that no change on screen may
    /// ever cause.
    pub fn layoutOwed(self: *Hub) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.transports.items) |t| {
            if (t.watch == .resuming) return true;
            if (t.watch == .watched and self.last_layout == null) return true;
        }
        return false;
    }

    /// `wake_fn` runs on any thread whenever a layout is owed.
    pub fn onLayoutOwed(self: *Hub, wake_fn: *const fn () void) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.layout_owed_fn = wake_fn;
    }

    fn wakeIfLayoutOwed(self: *Hub) void {
        if (!self.layoutOwed()) return;
        self.mutex.lock();
        const wake_fn = self.layout_owed_fn;
        self.mutex.unlock();
        if (wake_fn) |wake| wake();
    }

    fn isWatchedLocked(self: *const Hub) bool {
        for (self.transports.items) |t| {
            if (t.watch != .unwatched) return true;
        }
        return false;
    }

    fn forgetLayoutLocked(self: *Hub) void {
        if (self.last_layout) |last| self.allocator.free(last);
        self.last_layout = null;
    }

    /// Copy of the most recent layout, for a transport that just (re)connected.
    pub fn lastLayoutAlloc(self: *Hub, allocator: std.mem.Allocator) ?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const last = self.last_layout orelse return null;
        return allocator.dupe(u8, last) catch null;
    }

    // ---- outbound ---------------------------------------------------------

    pub fn sendOutput(self: *Hub, surface_id: []const u8, data: []const u8) void {
        if (data.len == 0) return;
        if (!self.wantsOutput()) return;
        const message = buildOutputMessage(self.allocator, surface_id, data) catch return;
        defer self.allocator.free(message);
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.transports.items) |t| {
            if (t.watch == .watched) t.send_fn(t.ctx, message);
        }
    }

    pub fn sendAiAgentOpenResult(self: *Hub, request_id: []const u8, status: AiAgentOpenStatus) void {
        if (request_id.len == 0) return;
        const message = buildAiAgentOpenResultMessage(self.allocator, request_id, status) catch return;
        defer self.allocator.free(message);
        self.broadcast(message);
    }

    /// Remembers the layout for late joiners, and sends it to who is watched
    /// when it changed. One that is resuming gets it in any case.
    pub fn sendLayout(self: *Hub, layout_json: []const u8) void {
        if (layout_json.len == 0) return;
        self.mutex.lock();
        defer self.mutex.unlock();
        // The last viewer left while this layout was built: it would go stale.
        if (self.transports.items.len > 0 and !self.isWatchedLocked()) return;
        const changed = if (self.last_layout) |last| !std.mem.eql(u8, last, layout_json) else true;
        if (changed) {
            const next_layout = self.allocator.dupe(u8, layout_json) catch return;
            self.forgetLayoutLocked();
            self.last_layout = next_layout;
        }
        for (self.transports.items) |*t| switch (t.watch) {
            .unwatched => {},
            .watched => if (changed) t.send_fn(t.ctx, layout_json),
            .resuming => {
                const resync = buildResyncLayout(self.allocator, layout_json) catch continue;
                defer self.allocator.free(resync);
                t.send_fn(t.ctx, resync);
                t.watch = .watched;
            },
        };
    }

    fn wantsOutput(self: *Hub) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.transports.items) |t| {
            if (t.watch == .watched) return true;
        }
        return false;
    }

    fn broadcast(self: *Hub, message: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.transports.items) |t| t.send_fn(t.ctx, message);
    }

    // ---- device control ---------------------------------------------------

    /// One handler at a time; registering again replaces it.
    pub fn registerCtlHandler(self: *Hub, ctx: *anyopaque, handler_fn: CtlHandlerFn) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.ctl_handler_ctx = ctx;
        self.ctl_handler_fn = handler_fn;
    }

    /// After this returns the hub never calls `ctx` again, so the handler may
    /// free itself. A no-op when another handler has replaced it.
    pub fn unregisterCtlHandler(self: *Hub, ctx: *anyopaque) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.ctl_handler_ctx != ctx) return;
        self.ctl_handler_ctx = null;
        self.ctl_handler_fn = null;
    }

    /// Queue one control frame on every control-capable transport. True when
    /// at least one of them took it.
    pub fn sendCtl(self: *Hub, message: []const u8) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        var sent = false;
        for (self.transports.items) |t| {
            const ctl_send_fn = t.ctl_send_fn orelse continue;
            if (ctl_send_fn(t.ctx, message)) sent = true;
        }
        return sent;
    }

    /// An inbound message from a control-capable transport, before
    /// `handleIncomingMessage`. True means it was a control frame and is dealt
    /// with (handed to the handler, or dropped when nothing handles control);
    /// the caller must not pass it on. A transport that does not carry control
    /// frames never calls this, which is what keeps them off the LAN channel.
    pub fn routeCtlMessage(self: *Hub, message: []const u8) bool {
        if (!isCtlMessage(message)) return false;
        self.dispatchCtl(.{ .message = message });
        return true;
    }

    /// A control-capable transport lost (or closed) its connection.
    pub fn ctlLinkDown(self: *Hub) void {
        self.dispatchCtl(.link_down);
    }

    fn dispatchCtl(self: *Hub, event: CtlEvent) void {
        // Held across the call so `unregisterCtlHandler` can promise the
        // handler is never entered again once it returns.
        self.mutex.lock();
        defer self.mutex.unlock();
        const handler_fn = self.ctl_handler_fn orelse return;
        handler_fn(self.ctl_handler_ctx.?, event);
    }

    // ---- sinks ------------------------------------------------------------

    pub fn registerSurface(self: *Hub, surface_id: [16]u8, ctx: *anyopaque, write_fn: SurfaceWriteFn) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.surface_sinks.items) |*sink| {
            if (std.mem.eql(u8, sink.id[0..], surface_id[0..])) {
                sink.ctx = ctx;
                sink.write_fn = write_fn;
                return;
            }
        }
        self.surface_sinks.append(self.allocator, .{ .id = surface_id, .ctx = ctx, .write_fn = write_fn }) catch {};
    }

    pub fn unregisterSurface(self: *Hub, surface_id: [16]u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.surface_sinks.items, 0..) |sink, i| {
            if (std.mem.eql(u8, sink.id[0..], surface_id[0..])) {
                _ = self.surface_sinks.swapRemove(i);
                return;
            }
        }
    }

    pub fn registerAiAgentOpener(self: *Hub, ctx: *anyopaque, open_fn: AiAgentOpenFn) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.ai_agent_open_ctx = ctx;
        self.ai_agent_open_fn = open_fn;
    }

    // ---- inbound ----------------------------------------------------------

    /// One relay-format JSON message from any transport. `ping`/`pong` are the
    /// transport's business and never reach here. Device-control frames are
    /// not handled here either: see `routeCtlMessage`.
    pub fn handleIncomingMessage(self: *Hub, message: []const u8) void {
        if (isJsonMessageType(message, "input-bytes")) {
            const surface_id = extractJsonString(message, "surfaceId") orelse return;
            const hex_data = extractJsonString(message, "data") orelse return;
            const decoded = decodeHexAlloc(self.allocator, hex_data) catch return;
            defer self.allocator.free(decoded);
            self.dispatchInput(surface_id, decoded);
            return;
        }
        if (isJsonMessageType(message, "open-ai-agent")) {
            const request_id = extractJsonString(message, "requestId") orelse return;
            self.dispatchAiAgentOpen(request_id);
        }
    }

    fn dispatchInput(self: *Hub, surface_id: []const u8, data: []const u8) void {
        if (data.len == 0) return;
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.surface_sinks.items) |sink| {
            if (std.mem.eql(u8, sink.id[0..], surface_id)) {
                sink.write_fn(sink.ctx, data);
                return;
            }
        }
    }

    fn dispatchAiAgentOpen(self: *Hub, request_id: []const u8) void {
        self.mutex.lock();
        const ctx = self.ai_agent_open_ctx;
        const open_fn = self.ai_agent_open_fn;
        self.mutex.unlock();

        if (ctx == null or open_fn == null) {
            self.sendAiAgentOpenResult(request_id, .failed);
            return;
        }
        open_fn.?(ctx.?, request_id);
    }
};

pub fn nextSurfaceId(out: *[16]u8) void {
    const id = next_surface_counter.fetchAdd(1, .monotonic);
    _ = std.mem.print(out, "{x:0>16}", .{id}) catch unreachable;
}

// ---- message builders -----------------------------------------------------

pub fn buildOutputMessage(allocator: std.mem.Allocator, surface_id: []const u8, data: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "{\"type\":\"output-bytes\",\"surfaceId\":\"");
    try appendJsonString(&out, allocator, surface_id);
    try out.appendSlice(allocator, "\",\"encoding\":\"hex\",\"data\":\"");
    try appendHex(&out, allocator, data);
    try out.appendSlice(allocator, "\"}");
    return out.toOwnedSlice(allocator);
}

/// The layout with `"resync":true` in it: whoever gets it must not keep what
/// it has on screen.
fn buildResyncLayout(allocator: std.mem.Allocator, layout_json: []const u8) ![]u8 {
    const head = "{\"type\":\"layout\",";
    if (!std.mem.startsWith(u8, layout_json, head)) return allocator.dupe(u8, layout_json);
    return std.mem.concat(allocator, u8, &.{ head, "\"resync\":true,", layout_json[head.len..] });
}

pub fn buildAiAgentOpenResultMessage(
    allocator: std.mem.Allocator,
    request_id: []const u8,
    status: AiAgentOpenStatus,
) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "{\"type\":\"open-ai-agent-result\",\"requestId\":\"");
    try appendJsonString(&out, allocator, request_id);
    try out.appendSlice(allocator, "\",\"status\":\"");
    try out.appendSlice(allocator, aiAgentOpenStatusJson(status));
    try out.appendSlice(allocator, "\"}");
    return out.toOwnedSlice(allocator);
}

fn aiAgentOpenStatusJson(status: AiAgentOpenStatus) []const u8 {
    return switch (status) {
        .opened => "opened",
        .no_profile => "no-profile",
        .failed => "failed",
    };
}

// ---- JSON helpers ---------------------------------------------------------

pub fn isJsonMessageType(message: []const u8, comptime kind: []const u8) bool {
    return std.mem.indexOf(u8, message, "\"type\":\"" ++ kind ++ "\"") != null;
}

/// The relay's word on whether anyone is looking; null for any other message.
pub fn parseViewersMessage(message: []const u8) ?bool {
    if (!isJsonMessageType(message, "viewers")) return null;
    if (std.mem.indexOf(u8, message, "\"watching\":true") != null) return true;
    if (std.mem.indexOf(u8, message, "\"watching\":false") != null) return false;
    return null;
}

/// Every device-control frame, in either direction: the type alone decides,
/// so a control frame this build does not know is still kept out of the
/// viewer path.
pub fn isCtlMessage(message: []const u8) bool {
    return std.mem.indexOf(u8, message, "\"type\":\"ctl-") != null;
}

pub fn extractJsonString(message: []const u8, field: []const u8) ?[]const u8 {
    var needle_buf: [64]u8 = undefined;
    if (field.len + 4 > needle_buf.len) return null;

    needle_buf[0] = '"';
    @memcpy(needle_buf[1..][0..field.len], field);
    needle_buf[field.len + 1] = '"';
    needle_buf[field.len + 2] = ':';
    needle_buf[field.len + 3] = '"';
    const needle = needle_buf[0 .. field.len + 4];

    const start = std.mem.indexOf(u8, message, needle) orelse return null;
    var i = start + needle.len;
    const value_start = i;
    while (i < message.len) : (i += 1) {
        if (message[i] == '"') return message[value_start..i];
        if (message[i] == '\\') return null;
    }
    return null;
}

pub fn decodeHexAlloc(allocator: std.mem.Allocator, hex: []const u8) ![]u8 {
    if (hex.len % 2 != 0) return error.InvalidHex;
    const out = try allocator.alloc(u8, hex.len / 2);
    errdefer allocator.free(out);

    for (out, 0..) |*byte, i| {
        const high = try hexValue(hex[i * 2]);
        const low = try hexValue(hex[i * 2 + 1]);
        byte.* = (high << 4) | low;
    }
    return out;
}

fn hexValue(ch: u8) !u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => error.InvalidHex,
    };
}

pub fn appendHex(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, data: []const u8) !void {
    const hex = "0123456789abcdef";
    for (data) |ch| {
        try out.append(allocator, hex[ch >> 4]);
        try out.append(allocator, hex[ch & 0x0f]);
    }
}

pub fn appendJsonString(out: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, data: []const u8) !void {
    const hex = "0123456789abcdef";
    var i: usize = 0;
    while (i < data.len) {
        const ch = data[i];
        switch (ch) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => {
                if (ch < 0x20) {
                    try out.appendSlice(allocator, "\\u00");
                    try out.append(allocator, hex[ch >> 4]);
                    try out.append(allocator, hex[ch & 0x0f]);
                } else if (ch < 0x80) {
                    try out.append(allocator, ch);
                } else {
                    const len = std.unicode.utf8ByteSequenceLength(ch) catch {
                        try out.appendSlice(allocator, "\\ufffd");
                        i += 1;
                        continue;
                    };
                    if (i + len > data.len) {
                        try out.appendSlice(allocator, "\\ufffd");
                        i += 1;
                        continue;
                    }
                    _ = std.unicode.utf8Decode(data[i .. i + len]) catch {
                        try out.appendSlice(allocator, "\\ufffd");
                        i += 1;
                        continue;
                    };
                    try out.appendSlice(allocator, data[i .. i + len]);
                    i += len;
                    continue;
                }
            },
        }
        i += 1;
    }
}

// ---- tests ----------------------------------------------------------------

const TestTransport = struct {
    allocator: std.mem.Allocator,
    received: std.ArrayListUnmanaged([]u8) = .empty,

    fn send(ctx: *anyopaque, message: []const u8) void {
        const self: *TestTransport = @ptrCast(@alignCast(ctx));
        const copy = self.allocator.dupe(u8, message) catch return;
        self.received.append(self.allocator, copy) catch self.allocator.free(copy);
    }

    fn deinit(self: *TestTransport) void {
        for (self.received.items) |m| self.allocator.free(m);
        self.received.deinit(self.allocator);
    }
};

const TestSink = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,

    fn write(ctx: *anyopaque, data: []const u8) void {
        const self: *TestSink = @ptrCast(@alignCast(ctx));
        self.len = @min(data.len, self.buf.len);
        @memcpy(self.buf[0..self.len], data[0..self.len]);
    }
};

const TestAiAgentOpenCtx = struct {
    called: bool = false,
    request_id_buf: [128]u8 = undefined,
    request_id_len: usize = 0,

    fn onOpen(ctx: *anyopaque, request_id: []const u8) void {
        const self: *TestAiAgentOpenCtx = @ptrCast(@alignCast(ctx));
        self.called = true;
        self.request_id_len = @min(request_id.len, self.request_id_buf.len);
        @memcpy(self.request_id_buf[0..self.request_id_len], request_id[0..self.request_id_len]);
    }
};

test "hub fans output out to every transport and dedupes layouts" {
    const allocator = std.testing.allocator;
    var hub = Hub.init(allocator);
    defer hub.deinit();
    var a = TestTransport{ .allocator = allocator };
    defer a.deinit();
    var b = TestTransport{ .allocator = allocator };
    defer b.deinit();
    hub.addTransport(&a, TestTransport.send);
    hub.addTransport(&b, TestTransport.send);

    hub.sendOutput("0000000000000001", "hi");
    hub.sendLayout("{\"type\":\"layout\",\"activeTab\":0,\"tabs\":[]}");
    hub.sendLayout("{\"type\":\"layout\",\"activeTab\":0,\"tabs\":[]}");

    try std.testing.expectEqual(@as(usize, 2), a.received.items.len);
    try std.testing.expectEqual(@as(usize, 2), b.received.items.len);
    try std.testing.expectEqualStrings(
        "{\"type\":\"output-bytes\",\"surfaceId\":\"0000000000000001\",\"encoding\":\"hex\",\"data\":\"6869\"}",
        a.received.items[0],
    );

    const last = hub.lastLayoutAlloc(allocator).?;
    defer allocator.free(last);
    try std.testing.expectEqualStrings("{\"type\":\"layout\",\"activeTab\":0,\"tabs\":[]}", last);

    hub.removeTransport(&a);
    hub.sendOutput("0000000000000001", "x");
    try std.testing.expectEqual(@as(usize, 2), a.received.items.len);
    try std.testing.expectEqual(@as(usize, 3), b.received.items.len);
}

const test_layout = "{\"type\":\"layout\",\"activeTab\":0,\"tabs\":[]}";
const test_layout_resync = "{\"type\":\"layout\",\"resync\":true,\"activeTab\":0,\"tabs\":[]}";

test "an unwatched transport gets no output or layout, then a resync layout first" {
    const allocator = std.testing.allocator;
    var hub = Hub.init(allocator);
    defer hub.deinit();
    var relay = TestTransport{ .allocator = allocator };
    defer relay.deinit();
    hub.addTransport(&relay, TestTransport.send);
    hub.sendLayout(test_layout);
    try std.testing.expectEqual(@as(usize, 1), relay.received.items.len);

    try std.testing.expect(!hub.setWatched(&relay, false));
    try std.testing.expect(!hub.wantsLayout());
    try std.testing.expect(!hub.layoutOwed());
    // What it had is out of date from here on.
    try std.testing.expect(hub.lastLayoutAlloc(allocator) == null);
    hub.sendOutput("0000000000000001", "hi");
    hub.sendLayout(test_layout);
    try std.testing.expectEqual(@as(usize, 1), relay.received.items.len);
    try std.testing.expect(hub.lastLayoutAlloc(allocator) == null);
    // An answer to a request is not part of the stream.
    hub.sendAiAgentOpenResult("req-1", .opened);
    try std.testing.expectEqual(@as(usize, 2), relay.received.items.len);

    try std.testing.expect(hub.setWatched(&relay, true));
    try std.testing.expect(!hub.setWatched(&relay, true));
    try std.testing.expect(hub.layoutOwed());
    // Output before the layout would land on a screen that is about to go.
    hub.sendOutput("0000000000000001", "hi");
    hub.sendLayout(test_layout);
    try std.testing.expect(!hub.layoutOwed());
    try std.testing.expectEqual(@as(usize, 3), relay.received.items.len);
    try std.testing.expectEqualStrings(test_layout_resync, relay.received.items[2]);

    hub.sendLayout(test_layout);
    hub.sendOutput("0000000000000001", "hi");
    try std.testing.expectEqual(@as(usize, 4), relay.received.items.len);
}

test "an unwatched relay leaves a phone on the LAN alone" {
    const allocator = std.testing.allocator;
    var hub = Hub.init(allocator);
    defer hub.deinit();
    var relay = TestTransport{ .allocator = allocator };
    defer relay.deinit();
    var phone = TestTransport{ .allocator = allocator };
    defer phone.deinit();
    hub.addTransport(&relay, TestTransport.send);
    _ = hub.setWatched(&relay, false);

    // Joining with no current layout to show: one is owed.
    hub.addTransport(&phone, TestTransport.send);
    try std.testing.expect(hub.layoutOwed());
    hub.sendLayout(test_layout);
    hub.sendOutput("0000000000000001", "hi");
    try std.testing.expectEqual(@as(usize, 2), phone.received.items.len);
    try std.testing.expectEqual(@as(usize, 0), relay.received.items.len);

    // The relay comes back to an unchanged layout, which only it needs.
    _ = hub.setWatched(&relay, true);
    hub.sendLayout(test_layout);
    try std.testing.expectEqual(@as(usize, 2), phone.received.items.len);
    try std.testing.expectEqual(@as(usize, 1), relay.received.items.len);
    try std.testing.expectEqualStrings(test_layout_resync, relay.received.items[0]);
}

var test_wakes: usize = 0;

fn testWake() void {
    test_wakes += 1;
}

test "the main loop is woken when a layout is owed, and only then" {
    const allocator = std.testing.allocator;
    var hub = Hub.init(allocator);
    defer hub.deinit();
    hub.onLayoutOwed(testWake);
    hub.sendLayout(test_layout);
    test_wakes = 0;

    var relay = TestTransport{ .allocator = allocator };
    defer relay.deinit();
    hub.addTransport(&relay, TestTransport.send);
    _ = hub.setWatched(&relay, false);
    try std.testing.expectEqual(@as(usize, 0), test_wakes);
    _ = hub.setWatched(&relay, true);
    try std.testing.expectEqual(@as(usize, 1), test_wakes);
}

test "parse the viewers message" {
    try std.testing.expectEqual(@as(?bool, true), parseViewersMessage("{\"type\":\"viewers\",\"watching\":true}"));
    try std.testing.expectEqual(@as(?bool, false), parseViewersMessage("{\"type\":\"viewers\",\"watching\":false}"));
    try std.testing.expectEqual(@as(?bool, null), parseViewersMessage("{\"type\":\"viewers\"}"));
    try std.testing.expectEqual(@as(?bool, null), parseViewersMessage("{\"type\":\"input-bytes\",\"watching\":true}"));
}

test "hub routes input-bytes to the registered surface sink" {
    const allocator = std.testing.allocator;
    var hub = Hub.init(allocator);
    defer hub.deinit();
    var sink = TestSink{};
    hub.registerSurface("0000000000000001".*, &sink, TestSink.write);

    hub.handleIncomingMessage("{\"type\":\"input-bytes\",\"surfaceId\":\"0000000000000001\",\"encoding\":\"hex\",\"data\":\"0d1b5b41\"}");
    try std.testing.expectEqualSlices(u8, "\r\x1b[A", sink.buf[0..sink.len]);

    hub.unregisterSurface("0000000000000001".*);
    sink.len = 0;
    hub.handleIncomingMessage("{\"type\":\"input-bytes\",\"surfaceId\":\"0000000000000001\",\"encoding\":\"hex\",\"data\":\"41\"}");
    try std.testing.expectEqual(@as(usize, 0), sink.len);
}

test "open ai agent message dispatches request id" {
    const allocator = std.testing.allocator;
    var hub = Hub.init(allocator);
    defer hub.deinit();

    var ctx = TestAiAgentOpenCtx{};
    hub.registerAiAgentOpener(&ctx, TestAiAgentOpenCtx.onOpen);
    hub.handleIncomingMessage("{\"type\":\"open-ai-agent\",\"requestId\":\"remote-ai-1\"}");

    try std.testing.expect(ctx.called);
    try std.testing.expectEqualStrings("remote-ai-1", ctx.request_id_buf[0..ctx.request_id_len]);
}

test "open ai agent without registered opener broadcasts failed result" {
    const allocator = std.testing.allocator;
    var hub = Hub.init(allocator);
    defer hub.deinit();
    var t = TestTransport{ .allocator = allocator };
    defer t.deinit();
    hub.addTransport(&t, TestTransport.send);

    hub.handleIncomingMessage("{\"type\":\"open-ai-agent\",\"requestId\":\"remote-ai-1\"}");

    try std.testing.expectEqual(@as(usize, 1), t.received.items.len);
    try std.testing.expectEqualStrings(
        "{\"type\":\"open-ai-agent-result\",\"requestId\":\"remote-ai-1\",\"status\":\"failed\"}",
        t.received.items[0],
    );
}

test "open ai agent result message escapes request id" {
    const allocator = std.testing.allocator;
    const message = try buildAiAgentOpenResultMessage(allocator, "remote-\"one", .no_profile);
    defer allocator.free(message);

    try std.testing.expectEqualStrings(
        "{\"type\":\"open-ai-agent-result\",\"requestId\":\"remote-\\\"one\",\"status\":\"no-profile\"}",
        message,
    );
}

test "buildOutputMessage preserves PTY bytes as hex" {
    const allocator = std.testing.allocator;
    const message = try buildOutputMessage(allocator, "0000000000000001", "\x1b[31mhi\r\n");
    defer allocator.free(message);

    try std.testing.expectEqualStrings(
        "{\"type\":\"output-bytes\",\"surfaceId\":\"0000000000000001\",\"encoding\":\"hex\",\"data\":\"1b5b33316d68690d0a\"}",
        message,
    );
}

test "remote json string replaces invalid utf8 bytes" {
    const allocator = std.testing.allocator;
    const bad = [_]u8{ 'o', 'k', ' ', 0xff, ' ', 0xc3 };
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);

    try appendJsonString(&out, allocator, bad[0..]);
    try std.testing.expectEqualStrings("ok \\ufffd \\ufffd", out.items);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out.items));
}

test "remote json string preserves valid multibyte utf8" {
    const allocator = std.testing.allocator;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);

    try appendJsonString(&out, allocator, "标题 🚀");
    try std.testing.expectEqualStrings("标题 🚀", out.items);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out.items));
}

test "decode input message bytes" {
    const allocator = std.testing.allocator;
    const bytes = try decodeHexAlloc(allocator, "0d1b5b41");
    defer allocator.free(bytes);

    try std.testing.expectEqualSlices(u8, "\r\x1b[A", bytes);
}

const TestCtlTransport = struct {
    stream: TestTransport,
    ctl: std.ArrayListUnmanaged([]u8) = .empty,
    accept: bool = true,

    fn send(ctx: *anyopaque, message: []const u8) void {
        const self: *TestCtlTransport = @ptrCast(@alignCast(ctx));
        TestTransport.send(&self.stream, message);
    }

    fn sendCtl(ctx: *anyopaque, message: []const u8) bool {
        const self: *TestCtlTransport = @ptrCast(@alignCast(ctx));
        if (!self.accept) return false;
        const copy = self.stream.allocator.dupe(u8, message) catch return false;
        self.ctl.append(self.stream.allocator, copy) catch {
            self.stream.allocator.free(copy);
            return false;
        };
        return true;
    }

    fn deinit(self: *TestCtlTransport) void {
        for (self.ctl.items) |m| self.stream.allocator.free(m);
        self.ctl.deinit(self.stream.allocator);
        self.stream.deinit();
    }
};

const TestCtlHandler = struct {
    allocator: std.mem.Allocator,
    messages: std.ArrayListUnmanaged([]u8) = .empty,
    link_downs: usize = 0,

    fn onEvent(ctx: *anyopaque, event: CtlEvent) void {
        const self: *TestCtlHandler = @ptrCast(@alignCast(ctx));
        switch (event) {
            .message => |message| {
                const copy = self.allocator.dupe(u8, message) catch return;
                self.messages.append(self.allocator, copy) catch self.allocator.free(copy);
            },
            .link_down => self.link_downs += 1,
        }
    }

    fn deinit(self: *TestCtlHandler) void {
        for (self.messages.items) |m| self.allocator.free(m);
        self.messages.deinit(self.allocator);
    }
};

const test_ctl_req = "{\"type\":\"ctl-req\",\"seq\":1,\"data\":\"AAAA\",\"peer\":\"a1b2c3d4\"}";

test "sendCtl reaches only control-capable transports, and never the stream lane" {
    const allocator = std.testing.allocator;
    var hub = Hub.init(allocator);
    defer hub.deinit();
    var relay = TestCtlTransport{ .stream = .{ .allocator = allocator } };
    defer relay.deinit();
    var lan = TestTransport{ .allocator = allocator };
    defer lan.deinit();
    hub.addCtlTransport(&relay, TestCtlTransport.send, TestCtlTransport.sendCtl);
    hub.addTransport(&lan, TestTransport.send);

    const frame = "{\"type\":\"ctl-res\",\"peer\":\"a1b2c3d4\",\"seq\":1,\"part\":0,\"last\":true,\"data\":\"AAAA\"}";
    try std.testing.expect(hub.sendCtl(frame));

    try std.testing.expectEqual(@as(usize, 1), relay.ctl.items.len);
    try std.testing.expectEqualStrings(frame, relay.ctl.items[0]);
    try std.testing.expectEqual(@as(usize, 0), relay.stream.received.items.len);
    try std.testing.expectEqual(@as(usize, 0), lan.received.items.len);

    // Ordinary output still goes to both, on the stream lane.
    hub.sendOutput("0000000000000001", "hi");
    try std.testing.expectEqual(@as(usize, 1), relay.stream.received.items.len);
    try std.testing.expectEqual(@as(usize, 1), lan.received.items.len);
    try std.testing.expectEqual(@as(usize, 1), relay.ctl.items.len);
}

test "sendCtl reports failure when no transport carries control frames or the lane is full" {
    const allocator = std.testing.allocator;
    var hub = Hub.init(allocator);
    defer hub.deinit();
    try std.testing.expect(!hub.sendCtl("{\"type\":\"ctl-error\",\"peer\":\"a1b2c3d4\",\"code\":\"busy\"}"));

    var lan = TestTransport{ .allocator = allocator };
    defer lan.deinit();
    hub.addTransport(&lan, TestTransport.send);
    try std.testing.expect(!hub.sendCtl("{\"type\":\"ctl-error\",\"peer\":\"a1b2c3d4\",\"code\":\"busy\"}"));
    try std.testing.expectEqual(@as(usize, 0), lan.received.items.len);

    var relay = TestCtlTransport{ .stream = .{ .allocator = allocator }, .accept = false };
    defer relay.deinit();
    hub.addCtlTransport(&relay, TestCtlTransport.send, TestCtlTransport.sendCtl);
    try std.testing.expect(!hub.sendCtl("{\"type\":\"ctl-error\",\"peer\":\"a1b2c3d4\",\"code\":\"busy\"}"));

    relay.accept = true;
    try std.testing.expect(hub.sendCtl("{\"type\":\"ctl-error\",\"peer\":\"a1b2c3d4\",\"code\":\"busy\"}"));
}

test "routeCtlMessage hands control frames to the handler and leaves the rest alone" {
    const allocator = std.testing.allocator;
    var hub = Hub.init(allocator);
    defer hub.deinit();
    var handler = TestCtlHandler{ .allocator = allocator };
    defer handler.deinit();
    hub.registerCtlHandler(&handler, TestCtlHandler.onEvent);

    try std.testing.expect(hub.routeCtlMessage(test_ctl_req));
    try std.testing.expect(hub.routeCtlMessage("{\"type\":\"ctl-peer-closed\",\"peer\":\"a1b2c3d4\"}"));
    try std.testing.expectEqual(@as(usize, 2), handler.messages.items.len);
    try std.testing.expectEqualStrings(test_ctl_req, handler.messages.items[0]);

    // Not a control frame: the caller passes it on to handleIncomingMessage.
    try std.testing.expect(!hub.routeCtlMessage("{\"type\":\"input-bytes\",\"surfaceId\":\"0000000000000001\",\"encoding\":\"hex\",\"data\":\"6869\"}"));
    try std.testing.expect(!hub.routeCtlMessage("{\"type\":\"peer-status\",\"wisptermConnected\":true}"));
    try std.testing.expectEqual(@as(usize, 2), handler.messages.items.len);

    hub.ctlLinkDown();
    try std.testing.expectEqual(@as(usize, 1), handler.link_downs);
}

test "a control frame is consumed even when nothing handles it, and never reaches a terminal" {
    const allocator = std.testing.allocator;
    var hub = Hub.init(allocator);
    defer hub.deinit();
    var sink = TestSink{};
    hub.registerSurface("0000000000000001".*, &sink, TestSink.write);

    // No handler registered (device control is off): claimed and dropped.
    try std.testing.expect(hub.routeCtlMessage(test_ctl_req));
    hub.ctlLinkDown();

    // The viewer path ignores a control frame handed to it directly, which is
    // all the LAN channel can do with one.
    hub.handleIncomingMessage(test_ctl_req);
    hub.handleIncomingMessage("{\"type\":\"ctl-open\",\"surfaceId\":\"0000000000000001\",\"data\":\"6869\"}");
    try std.testing.expectEqual(@as(usize, 0), sink.len);
}

test "an unregistered control handler is never called again" {
    const allocator = std.testing.allocator;
    var hub = Hub.init(allocator);
    defer hub.deinit();
    var first = TestCtlHandler{ .allocator = allocator };
    defer first.deinit();
    var second = TestCtlHandler{ .allocator = allocator };
    defer second.deinit();

    hub.registerCtlHandler(&first, TestCtlHandler.onEvent);
    hub.registerCtlHandler(&second, TestCtlHandler.onEvent);
    // A stale unregister must not remove the handler that replaced it.
    hub.unregisterCtlHandler(&first);
    try std.testing.expect(hub.routeCtlMessage(test_ctl_req));
    try std.testing.expectEqual(@as(usize, 0), first.messages.items.len);
    try std.testing.expectEqual(@as(usize, 1), second.messages.items.len);

    hub.unregisterCtlHandler(&second);
    try std.testing.expect(hub.routeCtlMessage(test_ctl_req));
    hub.ctlLinkDown();
    try std.testing.expectEqual(@as(usize, 1), second.messages.items.len);
    try std.testing.expectEqual(@as(usize, 0), second.link_downs);
}
