//! Controller side of ctl-over-relay: runs a control request on a paired
//! device. `wisptermctl --remote <name>` uses it directly; the one
//! released with WispTerm 1.52 and earlier reaches it through the loopback server's Forwarder. From here the request
//! travels sealed through the relay to that device's remote_host.zig.
//! Spec: docs/protocols/device-control.md
//!
//! Two layers:
//!
//!   * `Link` is one device: connect to the relay as a controller, prove the
//!     pairing key in a handshake, then send numbered sealed requests and put
//!     the fragments of each response back together. Several requests can be
//!     on their way at once: each is sent as soon as the one before it has
//!     gone out, one of the waiting threads reads the wire for all of them,
//!     and every answer goes to the request whose number it carries. So a
//!     request the device holds (`waitMs`) keeps nothing else waiting. A
//!     single thread never waits on anything but the `Wire`, so with a fake
//!     wire and a fake clock the link is deterministic.
//!   * `Manager` keeps one link per device in use, and from a housekeeping
//!     thread sends heartbeats and closes links nobody has used for a while.
//!
//! A request that has been sent is never sent again by this module: a
//! `send-text` that ran twice would type the command twice. When the answer
//! does not come, the caller is told so and decides.
//!
//! The WebSocket itself is behind `Wire` (remote_wire.zig), which keeps this
//! file free of platform code.
const std = @import("std");
const app_io = @import("../runtime.zig");
const protocol = @import("protocol.zig");
const remote_crypto = @import("remote_crypto.zig");
const remote_frame = @import("remote_frame.zig");
const peers_mod = @import("peers.zig");
const Address = @import("../remote_endpoint.zig").Address;
const forwarder_mod = @import("forwarder.zig");

/// How long the device has to answer `ctl-open`. A device that does not know
/// the key, or has device control switched off, never answers.
pub const handshake_timeout_ms: i64 = 5_000;
/// How long the whole response to one request may take. A request the device
/// was asked to hold (`waitMs`) is given that much on top.
pub const request_timeout_ms: i64 = 15_000;
/// How long the thread reading the wire stays there before it looks again at
/// the time limits of the requests in flight, and lets a thread that has to
/// close or reopen the connection have it.
pub const read_slice_ms: i64 = 100;
/// A link nobody has used for this long is closed.
pub const idle_timeout_ms: i64 = 10 * 60 * 1000;
/// Keeps an idle connection alive through proxies, like the relay client's.
pub const heartbeat_interval_ms: i64 = 25_000;
/// A response longer than this is not a response (the host stops at 4 MiB).
pub const max_response_bytes: usize = 4 * 1024 * 1024 + 4096;
/// Devices with a link at the same time.
pub const max_links: usize = 16;

const ping_message = "{\"type\":\"ping\"}";

/// Why a request did not get an answer from the device.
pub const Failure = enum(u8) {
    out_of_memory,
    shutting_down,
    pairing_unreadable,
    too_many_links,
    bad_relay_url,
    relay_unreachable,
    relay_unsupported,
    relay_full,
    relay_key_refused,
    device_offline,
    pairing_rejected,
    bad_handshake,
    device_busy,
    unsupported_version,
    connection_lost,
    session_reset,
    bad_response,
    request_too_large,
    timed_out,

    /// What `wisptermctl` prints.
    pub fn message(self: Failure) []const u8 {
        return switch (self) {
            .out_of_memory => "out of memory",
            .shutting_down => "WispTerm is shutting down",
            .pairing_unreadable => "cannot read the device pairing file",
            .too_many_links => "too many remote devices in use",
            .bad_relay_url => "invalid relay address for this device",
            .relay_unreachable => "cannot reach relay",
            .relay_unsupported => "relay does not support device control",
            .relay_full => "relay has too many controllers connected to this device",
            .relay_key_refused => "relay wants a relay key, and the one for this device is missing or wrong",
            .device_offline => "device offline",
            .pairing_rejected => "pairing rejected or remote control disabled",
            .bad_handshake => "device answered the handshake with a different pairing key",
            .device_busy => "device busy: too many controllers",
            .unsupported_version => "device does not support this version of device control",
            .connection_lost => "connection lost",
            .session_reset => "device had ended the control session and did not run the command; run it again",
            .bad_response => "device sent a response that cannot be read",
            .request_too_large => "request too large for device control",
            .timed_out => "timed out waiting for the device",
        };
    }

    pub fn code(self: Failure) ?protocol.ErrorCode {
        return if (self == .timed_out) .timeout else null;
    }
};

// ---- injected dependencies -------------------------------------------------

pub const Clock = struct {
    ctx: ?*anyopaque = null,
    now_fn: *const fn (ctx: ?*anyopaque) i64 = systemNow,

    pub fn now(self: Clock) i64 {
        return self.now_fn(self.ctx);
    }

    fn systemNow(_: ?*anyopaque) i64 {
        return app_io.milliTimestamp();
    }
};

pub const ConnectError = error{
    OutOfMemory,
    /// The relay address is not something that can be dialled.
    BadUrl,
    /// No HTTP answer at all.
    Unreachable,
    /// The relay answered, but not with a WebSocket for a controller: an old
    /// relay without `/ws/controller` (404, or a page).
    NotSupported,
    /// The relay already has its maximum number of controllers for the device.
    Full,
    /// The relay has a key of its own, and it was not given or is wrong.
    KeyRefused,
};

pub const Received = union(enum) {
    /// One text message. Allocated with the allocator the link was given.
    message: []u8,
    /// Nothing came within the time asked for.
    timeout,
    /// The connection is gone (or was never there).
    closed,
};

/// One controller connection to the relay. The link never runs two of
/// `connect`, `send`, `close` and `destroy` at the same time, nor `receive`
/// with any of them but `send`: a request goes out while another thread is
/// waiting in `receive` for the answers.
pub const Wire = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Dial `/ws/controller` of the session at `address`. Blocks until it
        /// is open or has failed.
        connect: *const fn (ctx: *anyopaque, address: Address) ConnectError!void,
        /// False when the message could not be handed to the connection.
        send: *const fn (ctx: *anyopaque, message: []const u8) bool,
        /// The next message, waiting up to `timeout_ms` for one (0 = only
        /// what has already arrived).
        receive: *const fn (ctx: *anyopaque, timeout_ms: u32) Received,
        /// Close the connection and forget what it had received. A closed
        /// wire can connect again.
        close: *const fn (ctx: *anyopaque) void,
        /// From any thread: make a `receive` in progress, and every later
        /// one, return `.closed`, and every later `connect` fail. For
        /// shutdown; there is no way back.
        interrupt: *const fn (ctx: *anyopaque) void,
        destroy: *const fn (ctx: *anyopaque) void,
    };

    fn connect(self: Wire, address: Address) ConnectError!void {
        return self.vtable.connect(self.ctx, address);
    }
    fn send(self: Wire, message: []const u8) bool {
        return self.vtable.send(self.ctx, message);
    }
    fn receive(self: Wire, timeout_ms: u32) Received {
        return self.vtable.receive(self.ctx, timeout_ms);
    }
    fn close(self: Wire) void {
        self.vtable.close(self.ctx);
    }
    fn interrupt(self: Wire) void {
        self.vtable.interrupt(self.ctx);
    }
    fn destroy(self: Wire) void {
        self.vtable.destroy(self.ctx);
    }
};

pub const WireFactory = struct {
    ctx: ?*anyopaque = null,
    /// A closed wire whose messages are allocated with `allocator`.
    create_fn: *const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator) error{OutOfMemory}!Wire,
};

/// Where the pairings come from: the pairing file in production.
pub const Lookup = struct {
    ctx: ?*anyopaque = null,
    load_fn: *const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator) anyerror!peers_mod.Peers,
};

// ---- one device ------------------------------------------------------------

pub const Outcome = union(enum) {
    /// The device's reply line, newline-terminated. Caller frees.
    reply: []u8,
    failure: Failure,
};

/// What `remotes` shows of a link.
pub const Status = struct {
    /// A session is established: the next request goes straight out.
    connected: bool = false,
    access: protocol.Access = .read,
    device_buf: [peers_mod.max_name_len]u8 = undefined,
    device_len: u8 = 0,
    /// There has been a session: the device was reached.
    reached: bool = false,
    /// The run of WispTerm the last session was with; null when it did not say
    /// (1.52 and earlier). Kept when the session ends.
    instance: ?protocol.Instance = null,
    /// Why the last request failed; null after one that was answered.
    last_failure: ?Failure = null,

    pub fn device(self: *const Status) []const u8 {
        return self.device_buf[0..self.device_len];
    }
};

pub const Link = struct {
    allocator: std.mem.Allocator,
    wire: Wire,
    clock: Clock = .{},

    /// Guards everything below but `shown`. Whoever connects, proves the
    /// pairing, sends or closes holds it; the reader lets go of it only while
    /// it waits on the wire.
    mutex: app_io.Mutex = .{},
    /// A request was settled, the reader came back from the wire, or the
    /// link is no longer being prepared.
    changed: app_io.Condition = .{},
    /// A thread is connecting, proving the pairing, sending a request or
    /// closing: one at a time, also while it waits for the reader.
    preparing: bool = false,
    /// A thread is waiting on the wire, for every request in flight.
    reading: bool = false,
    /// Sent and not yet settled. Never any without a session.
    flights: ?*Flight = null,

    /// The wire is open to the relay.
    connected: bool = false,
    session: ?Session = null,
    /// Identifies the pairing the connection and session were made for. A
    /// re-paired device (new key, relay or session key) starts over.
    fingerprint: [Sha256.digest_length]u8 = @splat(0),
    last_used_ms: i64 = 0,
    last_sent_ms: i64 = 0,
    last_failure: ?Failure = null,
    reached: bool = false,
    instance: ?protocol.Instance = null,

    /// What `status` returns, so that it never waits behind a handshake.
    shown_mutex: app_io.Mutex = .{},
    shown: Status = .{},

    const Sha256 = std.crypto.hash.sha2.Sha256;

    const Session = struct {
        key: remote_crypto.Key,
        seq: remote_crypto.Seq = .{},
        access: protocol.Access,
        device_buf: [peers_mod.max_name_len]u8 = undefined,
        device_len: u8 = 0,
        instance: ?protocol.Instance = null,
    };

    /// One request on its way: sent, its answer not yet complete. It lives in
    /// the frame of the `request` that waits for it, and is not touched by
    /// anyone else once it is settled.
    const Flight = struct {
        seq: u64 = 0,
        deadline_ms: i64 = 0,
        /// The answer so far, in the link's allocator: the thread that reads
        /// it off the wire need not be the one that asked.
        body: std.ArrayListUnmanaged(u8) = .empty,
        part: u32 = 0,
        result: ?Result = null,
        next: ?*Flight = null,
    };

    const Result = union(enum) {
        /// The reply line, in the link's allocator.
        reply: []u8,
        failure: Failure,
    };

    /// Close the connection and release the wire. No request may be in
    /// flight.
    pub fn deinit(self: *Link) void {
        self.reset();
        self.wire.destroy();
    }

    /// As of the last request sent or answered, heartbeat or reset.
    pub fn status(self: *Link) Status {
        self.shown_mutex.lock();
        defer self.shown_mutex.unlock();
        return self.shown;
    }

    /// With the lock held.
    fn show(self: *Link) void {
        var out: Status = .{ .last_failure = self.last_failure, .reached = self.reached, .instance = self.instance };
        if (self.session) |*session| {
            out.connected = true;
            out.access = session.access;
            out.device_len = session.device_len;
            @memcpy(out.device_buf[0..session.device_len], session.device_buf[0..session.device_len]);
        }
        self.shown_mutex.lock();
        defer self.shown_mutex.unlock();
        self.shown = out;
    }

    /// Run `line` (one request line, without a token) on `target`. The reply
    /// is allocated with `reply_allocator`. `hold_ms` is how long the line
    /// asks the device to hold it (`protocol.requestHoldMs`): the answer is
    /// waited for that much longer.
    ///
    /// From any thread, and from several at once: each request is sent as
    /// soon as the one before it has gone out, and waits for its own answer.
    pub fn request(
        self: *Link,
        reply_allocator: std.mem.Allocator,
        target: *const peers_mod.Target,
        line: []const u8,
        hold_ms: u32,
    ) Outcome {
        var flight: Flight = .{};
        const outcome: Outcome = if (self.launch(&flight, target, line, hold_ms)) |failure|
            .{ .failure = failure }
        else
            self.land(&flight, reply_allocator);

        self.mutex.lock();
        defer self.mutex.unlock();
        self.last_failure = switch (outcome) {
            .reply => null,
            .failure => |failure| failure,
        };
        self.show();
        return outcome;
    }

    /// Get the link ready and send `line`. Null when it is on its way as
    /// `flight`, whose answer `land` waits for.
    fn launch(
        self: *Link,
        flight: *Flight,
        target: *const peers_mod.Target,
        line: []const u8,
        hold_ms: u32,
    ) ?Failure {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.prepare();
        defer self.prepared();
        if (self.ready(target)) |failure| return failure;
        return self.dispatch(flight, line, hold_ms);
    }

    /// Connect to `target` and prove the pairing, without asking it anything.
    /// Null when the device answered.
    pub fn open(self: *Link, target: *const peers_mod.Target) ?Failure {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.prepare();
        defer self.prepared();
        return self.ready(target);
    }

    /// With the lock held, by the thread preparing the link: see that there is
    /// a session with `target` that can number another request.
    fn ready(self: *Link, target: *const peers_mod.Target) ?Failure {
        self.last_used_ms = self.clock.now();

        const fingerprint = targetFingerprint(target);
        if (!std.mem.eql(u8, &fingerprint, &self.fingerprint)) {
            self.close(.connection_lost);
            self.fingerprint = fingerprint;
        }

        // What arrived since the last request: the device may have gone, or
        // the relay may have closed the connection. With requests in flight
        // the reader takes in everything, and what it reads is theirs.
        if (self.flights == null) self.drain();

        // A spent counter cannot number another request: start over, on a
        // new connection (what is in flight goes with the old one).
        if (self.session) |*session| {
            if (session.seq.last >= remote_crypto.max_seq) self.close(.connection_lost);
        }
        if (!self.connected) {
            if (self.connect(target)) |failure| return failure;
        }
        if (self.session == null) {
            if (self.handshake(target)) |failure| return failure;
        }
        return null;
    }

    /// With the lock held, the connection closed and nobody on the wire.
    fn connect(self: *Link, target: *const peers_mod.Target) ?Failure {
        std.debug.assert(!self.reading and self.flights == null);
        self.wire.connect(.{ .server_url = target.server_url, .session_key = target.session_key, .relay_key = target.relay_key }) catch |err| return connectFailure(err);
        self.connected = true;
        self.last_sent_ms = self.clock.now();
        return null;
    }

    /// Wait for the answer to `flight`.
    fn land(self: *Link, flight: *Flight, reply_allocator: std.mem.Allocator) Outcome {
        const result = result: {
            self.mutex.lock();
            defer self.mutex.unlock();
            // One thread reads the wire for all; the others wait to be told,
            // and one of them takes over when the reader has its own answer.
            while (flight.result == null) {
                if (self.reading) self.changed.wait(&self.mutex) else self.read();
            }
            break :result flight.result.?;
        };
        switch (result) {
            .failure => |failure| return .{ .failure = failure },
            .reply => |body| {
                defer self.allocator.free(body);
                const reply = reply_allocator.dupe(u8, body) catch return .{ .failure = .out_of_memory };
                return .{ .reply = reply };
            },
        }
    }

    /// Heartbeat and idle close. Called between requests.
    pub fn tick(self: *Link) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        // In use: the requests keep the connection alive themselves, and
        // what arrives is theirs to read.
        if (self.preparing or self.reading or self.flights != null) return;
        defer self.show();
        if (!self.connected) return;
        self.drain();
        if (!self.connected) return;

        const now = self.clock.now();
        if (now - self.last_used_ms >= idle_timeout_ms) return self.close(.connection_lost);
        if (now - self.last_sent_ms >= heartbeat_interval_ms) {
            if (!self.send(ping_message)) self.close(.connection_lost);
        }
    }

    /// Close the connection. Requests in flight are lost; the next one
    /// connects again.
    pub fn reset(self: *Link) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.prepare();
        defer self.prepared();
        self.close(.connection_lost);
    }

    /// With the lock held: become the one thread that prepares the link.
    fn prepare(self: *Link) void {
        while (self.preparing) self.changed.wait(&self.mutex);
        self.preparing = true;
    }

    fn prepared(self: *Link) void {
        self.preparing = false;
        self.show();
        self.changed.broadcast();
    }

    /// With the lock held, by the thread preparing the link, by the reader, or
    /// by the housekeeping pass on a link nobody is using: end every request
    /// in flight with `failure` and close the connection.
    /// Whoever was reading the wire for those requests may still be on it,
    /// and comes back within `read_slice_ms`: the wire is closed after that.
    /// This is the only way requests end while their reader is on the wire,
    /// so a thread that prepares the link with none in flight has the wire
    /// to itself.
    fn close(self: *Link, failure: Failure) void {
        self.settleAll(failure);
        while (self.reading) self.changed.wait(&self.mutex);
        if (self.connected) self.wire.close();
        self.connected = false;
        self.dropSession();
    }

    /// With the lock held, by the reader: the device no longer has the
    /// session. The connection to the relay stays.
    fn endSession(self: *Link, failure: Failure) void {
        self.settleAll(failure);
        self.dropSession();
    }

    fn dropSession(self: *Link) void {
        if (self.session) |*session| remote_crypto.wipe(&session.key);
        self.session = null;
    }

    fn send(self: *Link, message: []const u8) bool {
        self.last_sent_ms = self.clock.now();
        return self.wire.send(message);
    }

    /// The connection failed under the thread preparing the link.
    fn lost(self: *Link) Failure {
        self.close(.connection_lost);
        return .connection_lost;
    }

    // ---- requests in flight ----

    fn settle(self: *Link, flight: *Flight, result: Result) void {
        var at: *?*Flight = &self.flights;
        while (at.*) |entry| : (at = &entry.next) {
            if (entry != flight) continue;
            at.* = flight.next;
            break;
        }
        flight.next = null;
        flight.body.deinit(self.allocator);
        flight.body = .empty;
        flight.result = result;
        self.changed.broadcast();
    }

    fn settleAll(self: *Link, failure: Failure) void {
        while (self.flights) |flight| self.settle(flight, .{ .failure = failure });
    }

    fn findFlight(self: *Link, seq: u64) ?*Flight {
        var it = self.flights;
        while (it) |flight| : (it = flight.next) {
            if (flight.seq == seq) return flight;
        }
        return null;
    }

    /// With the lock held, a session and the wire prepared: number, seal and
    /// send `line`, and put it among the requests in flight.
    fn dispatch(self: *Link, flight: *Flight, line: []const u8, hold_ms: u32) ?Failure {
        const session = &self.session.?;
        // The number is taken for good only once the frame has gone out.
        var numbering = session.seq;
        const seq = numbering.next() orelse unreachable; // checked by the caller

        const plain = std.mem.trimEnd(u8, line, "\r\n");
        const sealed = remote_crypto.seal(self.allocator, session.key, remote_crypto.Aad.request(seq).slice(), plain) catch
            return .out_of_memory;
        defer self.allocator.free(sealed);
        const frame = remote_frame.encode(self.allocator, .{ .req = .{ .seq = seq, .data = sealed } }) catch |err| return switch (err) {
            error.FrameTooLarge => .request_too_large,
            else => .out_of_memory,
        };
        defer self.allocator.free(frame);
        // Under the lock: the device takes the numbers in order only.
        if (!self.send(frame)) return self.lost();
        session.seq = numbering;

        flight.* = .{
            .seq = seq,
            // The cap is the protocol's own: nothing is waited for longer
            // than a device would hold it, whatever the caller passes.
            .deadline_ms = self.clock.now() + request_timeout_ms + @min(hold_ms, protocol.max_wait_ms),
        };
        var at: *?*Flight = &self.flights;
        while (at.*) |entry| at = &entry.next;
        at.* = flight;
        return null;
    }

    /// With the lock held, nobody on the wire and a request in flight: wait
    /// on the wire a short while, for all of them, and take in what comes.
    fn read(self: *Link) void {
        const now = self.clock.now();
        var due: i64 = std.math.maxInt(i64);
        var it = self.flights;
        while (it) |flight| : (it = flight.next) due = @min(due, flight.deadline_ms);
        if (due <= now) return self.overdue(now);

        self.reading = true;
        self.mutex.unlock();
        const received = self.wire.receive(@intCast(@min(due - now, read_slice_ms)));
        self.mutex.lock();
        self.reading = false;
        self.changed.broadcast();

        // Also when another thread has ended the requests meanwhile and is
        // waiting for the wire: it closes the connection whatever this finds.
        switch (received) {
            .timeout => {},
            .closed => self.close(.connection_lost),
            .message => |message| {
                defer self.allocator.free(message);
                self.take(message);
            },
        }
    }

    /// An answer did not come in time. Whether the device is slow, has
    /// switched control off or has dropped the pairing cannot be told from
    /// here, and the answer may yet come. The connection ends: on a new one
    /// that answer can no longer arrive, and the next request asks the
    /// device afresh and learns which it was. What else was in flight goes
    /// with the connection.
    fn overdue(self: *Link, now: i64) void {
        while (self.flights) |flight| {
            self.settle(flight, .{ .failure = if (flight.deadline_ms <= now) .timed_out else .connection_lost });
        }
        self.close(.connection_lost);
    }

    fn take(self: *Link, message: []const u8) void {
        var incoming = parseIncoming(self.allocator, message);
        defer incoming.deinit();
        switch (incoming) {
            .other => {},
            // The device left the relay: its sessions went with it.
            .host_status => |online| if (!online) self.endSession(.connection_lost),
            .frame => |parsed| switch (parsed.frame) {
                // The device only ever reports an error for a session it has
                // just ended, or never had: what it held is dropped, what
                // reached it since was not run.
                .err => self.endSession(.session_reset),
                .res => |res| self.takePart(res.seq, res.part, res.last, res.data),
                else => {},
            },
        }
    }

    /// One part of an answer. What is not the answer to anything asked ends
    /// the connection for every request in flight (`.bad_response`): nothing
    /// more can be trusted on this session, nor what is still on its way
    /// (the rest of an answer in several parts). So does an answer there is
    /// no memory to keep: the rest of it could not be told from the above.
    fn takePart(self: *Link, seq: u64, part: u32, last: bool, data: []const u8) void {
        const session = if (self.session) |*session| session else return self.close(.bad_response);
        const flight = self.findFlight(seq) orelse return self.close(.bad_response);
        if (part != flight.part) return self.close(.bad_response);

        const piece = remote_crypto.open(self.allocator, session.key, remote_crypto.Aad.response(seq, part).slice(), data) catch |err| switch (err) {
            error.OutOfMemory => return self.close(.out_of_memory),
            else => return self.close(.bad_response),
        };
        defer self.allocator.free(piece);
        if (flight.body.items.len + piece.len > max_response_bytes) return self.close(.bad_response);
        flight.body.appendSlice(self.allocator, piece) catch return self.close(.out_of_memory);
        if (!last) {
            flight.part += 1;
            return;
        }
        if (flight.body.items.len == 0 or flight.body.items[flight.body.items.len - 1] != '\n') {
            flight.body.append(self.allocator, '\n') catch return self.close(.out_of_memory);
        }
        const reply = flight.body.toOwnedSlice(self.allocator) catch return self.close(.out_of_memory);
        self.settle(flight, .{ .reply = reply });
    }

    /// Take in what has already arrived, without waiting. With the lock
    /// held, no request in flight and nobody on the wire.
    fn drain(self: *Link) void {
        std.debug.assert(!self.reading and self.flights == null);
        if (!self.connected) return;
        // Bounded, so a relay that never stops sending cannot hold a request
        // here: what is left is read by the request itself.
        var budget: usize = 256;
        while (budget > 0) : (budget -= 1) {
            switch (self.wire.receive(0)) {
                .timeout => return,
                .closed => return self.close(.connection_lost),
                .message => |message| {
                    defer self.allocator.free(message);
                    var incoming = parseIncoming(self.allocator, message);
                    defer incoming.deinit();
                    switch (incoming) {
                        // The device left the relay: its sessions went with it.
                        .host_status => |online| if (!online) self.dropSession(),
                        // The device only ever reports an error for a session
                        // it has just ended, or never had.
                        .frame => |parsed| if (parsed.frame == .err) self.dropSession(),
                        .other => {},
                    }
                },
            }
        }
    }

    /// With the lock held, no request in flight and nobody on the wire.
    fn handshake(self: *Link, target: *const peers_mod.Target) ?Failure {
        std.debug.assert(!self.reading and self.flights == null);
        const nc = remote_crypto.randomHandshakeNonce();
        const opening = remote_frame.encode(self.allocator, .{ .open = .{
            .key_id = remote_crypto.keyId(target.key),
            .nc = nc,
        } }) catch return .out_of_memory;
        defer self.allocator.free(opening);
        if (!self.send(opening)) return self.lost();

        // An answer that does not open under our key is not believed, but it
        // is remembered: it tells "wrong key" from "no answer".
        var saw_bad_ack = false;
        const deadline = self.clock.now() + handshake_timeout_ms;
        while (true) {
            const remaining = deadline - self.clock.now();
            if (remaining <= 0) return if (saw_bad_ack) .bad_handshake else .pairing_rejected;
            const message = switch (self.wire.receive(@intCast(remaining))) {
                .timeout => continue,
                .closed => return self.lost(),
                .message => |message| message,
            };
            defer self.allocator.free(message);
            var incoming = parseIncoming(self.allocator, message);
            defer incoming.deinit();

            switch (incoming) {
                .other => {},
                .host_status => |online| if (!online) return .device_offline,
                .frame => |parsed| switch (parsed.frame) {
                    .open_ack => |ack| {
                        var session_key = remote_crypto.deriveSessionKey(target.key, nc, ack.nh);
                        defer remote_crypto.wipe(&session_key);
                        const grant = remote_crypto.open(self.allocator, session_key, remote_crypto.Aad.ack().slice(), ack.data) catch |err| switch (err) {
                            error.OutOfMemory => return .out_of_memory,
                            // Possibly the late answer to an earlier attempt.
                            else => {
                                saw_bad_ack = true;
                                continue;
                            },
                        };
                        defer self.allocator.free(grant);
                        var session: Session = .{ .key = session_key, .access = .read };
                        if (!parseGrant(self.allocator, grant, &session)) return .bad_response;
                        self.session = session;
                        self.reached = true;
                        self.instance = session.instance;
                        return null;
                    },
                    // Only an error about the handshake itself (no `seq`); one
                    // with a number answers a request of an earlier session.
                    .err => |err| if (err.seq == 0) return switch (err.code) {
                        .busy => .device_busy,
                        .unsupported_version => .unsupported_version,
                        .bad_session, .unknown => .pairing_rejected,
                    },
                    else => {},
                },
            }
        }
    }
};

fn connectFailure(err: ConnectError) Failure {
    return switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.BadUrl => .bad_relay_url,
        error.Unreachable => .relay_unreachable,
        error.NotSupported => .relay_unsupported,
        error.Full => .relay_full,
        error.KeyRefused => .relay_key_refused,
    };
}

fn targetFingerprint(target: *const peers_mod.Target) [Link.Sha256.digest_length]u8 {
    var hasher = Link.Sha256.init(.{});
    hasher.update(target.server_url);
    hasher.update(&.{0});
    hasher.update(target.session_key);
    hasher.update(&.{0});
    hasher.update(target.relay_key);
    hasher.update(&.{0});
    hasher.update(&target.key);
    var out: [Link.Sha256.digest_length]u8 = undefined;
    hasher.final(&out);
    return out;
}

/// What a controller can be sent: a `ctl-*` frame from the device, or the
/// relay saying whether the device is connected.
const Incoming = union(enum) {
    frame: remote_frame.Parsed,
    host_status: bool,
    /// Anything else (`pong`, a malformed frame, a message of a newer relay).
    other,

    fn deinit(self: *Incoming) void {
        if (self.* == .frame) self.frame.deinit();
    }
};

fn parseIncoming(allocator: std.mem.Allocator, message: []const u8) Incoming {
    if (remote_frame.parse(allocator, message)) |parsed| {
        return .{ .frame = parsed };
    } else |err| switch (err) {
        error.NotCtlFrame => {},
        else => return .other,
    }

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, message, .{}) catch return .other;
    defer parsed.deinit();
    if (parsed.value != .object) return .other;
    const obj = parsed.value.object;
    const type_value = obj.get("type") orelse return .other;
    if (type_value != .string or !std.mem.eql(u8, type_value.string, "peer-status")) return .other;
    const connected = obj.get("wisptermConnected") orelse return .other;
    if (connected != .bool) return .other;
    return .{ .host_status = connected.bool };
}

/// The opened `ctl-open-ack`:
/// `{"device":"…","access":"read|write","instance":"…"}`.
fn parseGrant(allocator: std.mem.Allocator, grant: []const u8, session: *Link.Session) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, grant, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const obj = parsed.value.object;

    const access_value = obj.get("access") orelse return false;
    if (access_value != .string) return false;
    session.access = protocol.Access.parse(access_value.string) orelse return false;

    // The name is for display only; the pairing key says who this is.
    if (obj.get("device")) |device| {
        if (device == .string) {
            const len = @min(device.string.len, session.device_buf.len);
            @memcpy(session.device_buf[0..len], device.string[0..len]);
            session.device_len = @intCast(len);
        }
    }
    if (obj.get("instance")) |instance| {
        if (instance == .string and protocol.validHexId(instance.string, @typeInfo(protocol.Instance).array.len))
            session.instance = instance.string[0..@typeInfo(protocol.Instance).array.len].*;
    }
    return true;
}

pub const Check = union(enum) {
    /// The device answered; `Status` says what it grants.
    connected: Status,
    failure: Failure,
};

/// Whether `target` can be reached and accepts its pairing. Nothing is run on
/// it, and it does not count as being controlled.
pub fn check(allocator: std.mem.Allocator, wires: WireFactory, clock: Clock, target: *const peers_mod.Target) Check {
    const wire = wires.create_fn(wires.ctx, allocator) catch return .{ .failure = .out_of_memory };
    var link: Link = .{ .allocator = allocator, .wire = wire, .clock = clock };
    defer link.deinit();
    if (link.open(target)) |failure| return .{ .failure = failure };
    return .{ .connected = link.status() };
}

pub const Presence = union(enum) {
    /// Whether a WispTerm is on the relay under that session key.
    online: bool,
    failure: Failure,
};

/// Ask the relay whether the device is connected to it. Needs no pairing: the
/// relay tells every controller that connects.
pub fn presence(
    allocator: std.mem.Allocator,
    wires: WireFactory,
    clock: Clock,
    address: Address,
) Presence {
    const wire = wires.create_fn(wires.ctx, allocator) catch return .{ .failure = .out_of_memory };
    defer wire.destroy();
    wire.connect(address) catch |err| return .{ .failure = connectFailure(err) };
    defer wire.close();
    const deadline = clock.now() + handshake_timeout_ms;
    while (true) {
        const remaining = deadline - clock.now();
        if (remaining <= 0) return .{ .failure = .relay_unsupported };
        const message = switch (wire.receive(@intCast(remaining))) {
            .timeout => continue,
            .closed => return .{ .failure = .connection_lost },
            .message => |message| message,
        };
        defer allocator.free(message);
        var incoming = parseIncoming(allocator, message);
        defer incoming.deinit();
        if (incoming == .host_status) return .{ .online = incoming.host_status };
    }
}

// ---- every device ----------------------------------------------------------

pub const Options = struct {
    wires: WireFactory,
    lookup: Lookup = .{ .load_fn = filePeers },
    clock: Clock = .{},
};

pub const Manager = struct {
    allocator: std.mem.Allocator,
    wires: WireFactory,
    lookup: Lookup,
    clock: Clock,

    /// Guards `entries` and every entry's `users`.
    mutex: app_io.Mutex = .{},
    entries: std.ArrayListUnmanaged(*Entry) = .empty,
    shutting_down: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    thread: ?std.Thread = null,
    wake: app_io.Condition = .{},

    const sweep_interval_ms: u64 = 5_000;

    const Entry = struct {
        name_buf: [peers_mod.max_name_len]u8 = undefined,
        name_len: u8 = 0,
        /// Requests and sweeps holding this entry. Guarded by Manager.mutex;
        /// an entry is only freed at zero.
        users: u32 = 0,
        /// Takes requests from several threads at once.
        link: Link,

        fn name(self: *const Entry) []const u8 {
            return self.name_buf[0..self.name_len];
        }
    };

    pub fn create(allocator: std.mem.Allocator, options: Options) error{OutOfMemory}!*Manager {
        const self = try allocator.create(Manager);
        self.* = .{
            .allocator = allocator,
            .wires = options.wires,
            .lookup = options.lookup,
            .clock = options.clock,
        };
        return self;
    }

    /// Start the housekeeping thread (heartbeats, idle close).
    pub fn start(self: *Manager) !void {
        self.thread = try std.Thread.spawn(.{}, housekeeping, .{self});
    }

    /// Refuse new requests and cut short the ones in flight. The loopback
    /// server is stopped between this and `destroy`, so that its workers come
    /// back promptly and none is left inside a link.
    pub fn beginShutdown(self: *Manager) void {
        self.shutting_down.store(true, .release);
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.entries.items) |entry| entry.link.wire.interrupt();
        self.wake.broadcast();
    }

    /// No request may be in flight (see `beginShutdown`).
    pub fn destroy(self: *Manager) void {
        self.beginShutdown();
        if (self.thread) |thread| thread.join();
        for (self.entries.items) |entry| {
            entry.link.deinit();
            self.allocator.destroy(entry);
        }
        self.entries.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn forwarder(self: *Manager) forwarder_mod.Forwarder {
        return .{ .ctx = self, .vtable = &.{ .forward = forwardFn, .list = listFn } };
    }

    fn forwardFn(ctx: *anyopaque, allocator: std.mem.Allocator, remote: []const u8, line: []const u8) error{OutOfMemory}![]u8 {
        const self: *Manager = @ptrCast(@alignCast(ctx));
        return self.forward(allocator, remote, line);
    }

    fn listFn(ctx: *anyopaque, allocator: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        const self: *Manager = @ptrCast(@alignCast(ctx));
        return self.listJson(allocator);
    }

    /// Run `line` on the paired device `remote`. Always a reply line, owned
    /// by `allocator`: what goes wrong on the way is an error reply.
    pub fn forward(self: *Manager, allocator: std.mem.Allocator, remote: []const u8, line: []const u8) error{OutOfMemory}![]u8 {
        // Read for every request, so a pairing added or removed applies to
        // the next command.
        var peers = self.lookup.load_fn(self.lookup.ctx, self.allocator) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return failureReply(allocator, .pairing_unreadable),
        };
        defer peers.deinit();
        const target = peers.findTarget(remote) orelse {
            const shown = remote[0..@min(remote.len, peers_mod.max_name_len)];
            const text = try allocator.print("unknown remote device: {s}", .{shown});
            defer allocator.free(text);
            return protocol.encodeError(allocator, text);
        };

        const entry = self.pin(target.name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooManyLinks => return failureReply(allocator, .too_many_links),
            error.ShuttingDown => return failureReply(allocator, .shutting_down),
        };
        defer self.unpin(entry);

        // A request the device will hold is not late until that time is up
        // as well.
        const hold_ms = protocol.requestHoldMs(self.allocator, line);

        // Not one at a time: a request the device holds must not keep the
        // next command for that device waiting.
        const outcome = entry.link.request(allocator, target, line, hold_ms);
        return switch (outcome) {
            .reply => |reply| reply,
            .failure => |failure| failureReply(
                allocator,
                // A request cut short by shutdown looks like a lost connection.
                if (self.shutting_down.load(.acquire)) .shutting_down else failure,
            ),
        };
    }

    /// The `remotes` result: every paired target and the state of its link.
    /// Null when the pairings cannot be read.
    pub fn listJson(self: *Manager, allocator: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        var peers = self.lookup.load_fn(self.lookup.ctx, self.allocator) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        defer peers.deinit();

        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, "{\"remotes\":[");
        for (peers.targets.items, 0..) |*target, i| {
            const status = self.statusOf(target.name);
            if (i != 0) try out.append(allocator, ',');
            try out.appendSlice(allocator, "{\"name\":");
            try appendJsonString(allocator, &out, target.name);
            try out.appendSlice(allocator, ",\"serverUrl\":");
            try appendJsonString(allocator, &out, target.server_url);
            try out.appendSlice(allocator, ",\"state\":");
            try appendJsonString(allocator, &out, if (status.connected) "connected" else "idle");
            if (status.connected) {
                try out.appendSlice(allocator, ",\"device\":");
                try appendJsonString(allocator, &out, status.device());
                try out.appendSlice(allocator, ",\"access\":");
                try appendJsonString(allocator, &out, status.access.label());
            }
            if (status.last_failure) |failure| {
                try out.appendSlice(allocator, ",\"lastError\":");
                try appendJsonString(allocator, &out, failure.message());
            }
            try out.append(allocator, '}');
        }
        try out.appendSlice(allocator, "]}");
        return try out.toOwnedSlice(allocator);
    }

    /// As of the last request to the paired device `name`.
    pub fn statusOf(self: *Manager, name: []const u8) Status {
        self.mutex.lock();
        defer self.mutex.unlock();
        const entry = self.findLocked(name) orelse return .{};
        return entry.link.status();
    }

    fn findLocked(self: *Manager, name: []const u8) ?*Entry {
        for (self.entries.items) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.name(), name)) return entry;
        }
        return null;
    }

    /// The entry of `name`, created if need be, held until `unpin`.
    ///
    /// Not once shutdown has begun. `beginShutdown` cuts short the links
    /// there are under this same lock, after raising the flag: a link is
    /// either refused here or is among those.
    fn pin(self: *Manager, name: []const u8) error{ OutOfMemory, TooManyLinks, ShuttingDown }!*Entry {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.shutting_down.load(.acquire)) return error.ShuttingDown;
        if (self.findLocked(name)) |entry| {
            entry.users += 1;
            return entry;
        }
        if (self.entries.items.len >= max_links and !self.evictOneLocked()) return error.TooManyLinks;

        const wire = try self.wires.create_fn(self.wires.ctx, self.allocator);
        errdefer wire.destroy();
        const entry = try self.allocator.create(Entry);
        errdefer self.allocator.destroy(entry);
        entry.* = .{
            .link = .{ .allocator = self.allocator, .wire = wire, .clock = self.clock },
            .users = 1,
        };
        const len = @min(name.len, entry.name_buf.len);
        @memcpy(entry.name_buf[0..len], name[0..len]);
        entry.name_len = @intCast(len);
        try self.entries.append(self.allocator, entry);
        return entry;
    }

    fn unpin(self: *Manager, entry: *Entry) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        entry.users -= 1;
    }

    /// Make room by closing a link nobody is using. With `mutex` held.
    fn evictOneLocked(self: *Manager) bool {
        var victim: ?usize = null;
        for (self.entries.items, 0..) |entry, i| {
            if (entry.users != 0) continue;
            // Nobody holds it and nobody can take it while `mutex` is held.
            const better = if (victim) |v| entry.link.last_used_ms < self.entries.items[v].link.last_used_ms else true;
            if (better) victim = i;
        }
        const index = victim orelse return false;
        self.removeLocked(index);
        return true;
    }

    fn removeLocked(self: *Manager, index: usize) void {
        const entry = self.entries.swapRemove(index);
        entry.link.deinit();
        self.allocator.destroy(entry);
    }

    /// One housekeeping pass: heartbeat and idle close on every link nobody
    /// is using, and forget the links that are closed and have been unused
    /// for a while. Called by the housekeeping thread; tests call it directly.
    pub fn sweep(self: *Manager) void {
        var held: [max_links]*Entry = undefined;
        var count: usize = 0;
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            for (self.entries.items) |entry| {
                // In use: the request itself keeps the link alive.
                if (entry.users != 0) continue;
                entry.users += 1;
                held[count] = entry;
                count += 1;
            }
        }
        // Outside the manager's lock: a heartbeat is a network send, and no
        // other device's request should wait behind it.
        for (held[0..count]) |entry| entry.link.tick();

        const now = self.clock.now();
        self.mutex.lock();
        defer self.mutex.unlock();
        for (held[0..count]) |entry| entry.users -= 1;
        var i: usize = 0;
        while (i < self.entries.items.len) {
            const entry = self.entries.items[i];
            const stale = entry.users == 0 and !entry.link.connected and
                now - entry.link.last_used_ms >= idle_timeout_ms;
            if (stale) self.removeLocked(i) else i += 1;
        }
    }

    fn housekeeping(self: *Manager) void {
        while (true) {
            {
                self.mutex.lock();
                defer self.mutex.unlock();
                if (self.shutting_down.load(.acquire)) return;
                self.wake.timedWait(&self.mutex, sweep_interval_ms * std.time.ns_per_ms) catch {};
                if (self.shutting_down.load(.acquire)) return;
            }
            self.sweep();
        }
    }
};

fn failureReply(allocator: std.mem.Allocator, failure: Failure) error{OutOfMemory}![]u8 {
    if (failure.code()) |code| return protocol.encodeErrorCode(allocator, failure.message(), code);
    return protocol.encodeError(allocator, failure.message());
}

fn appendJsonString(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), text: []const u8) error{OutOfMemory}!void {
    const encoded = try std.json.Stringify.valueAlloc(allocator, std.json.Value{ .string = text }, .{});
    defer allocator.free(encoded);
    try out.appendSlice(allocator, encoded);
}

fn filePeers(_: ?*anyopaque, allocator: std.mem.Allocator) anyerror!peers_mod.Peers {
    return peers_mod.read(allocator);
}

// ---- tests ----
// The link is tested against the real host core (remote_host.zig), joined by
// a fake relay: what one side seals the other has to open.
const t = std.testing;
const control_mod = @import("control.zig");
const key_names = @import("key_names.zig");
const remote_host = @import("remote_host.zig");

fn testKey(seed: u8) remote_crypto.Key {
    var key: remote_crypto.Key = undefined;
    for (&key, 0..) |*b, i| b.* = seed +% @as(u8, @intCast(i));
    return key;
}

const laptop_key = testKey(1);
const tablet_key = testKey(101);
const stranger_key = testKey(201);

/// How often the device looks at a request it holds.
const remote_host_poll_ms: u32 = 100;

const FakeControl = struct {
    sent: std.ArrayListUnmanaged(u8) = .empty,
    big_text: []const u8 = "",
    /// What is on the screen of "s1".
    screen: []const u8 = "screen",
    /// The agent is working until the net's clock reads this.
    busy_until_ms: ?i64 = null,
    clock_ms: ?*const i64 = null,

    fn from(ctx: *anyopaque) *FakeControl {
        return @ptrCast(@alignCast(ctx));
    }
    fn list_panes(_: *anyopaque, a: std.mem.Allocator) anyerror!?[]u8 {
        return try a.dupe(u8, "{\"tabs\":[]}");
    }
    fn ui_state(_: *anyopaque, a: std.mem.Allocator) anyerror!?[]u8 {
        return try a.dupe(u8, "{}");
    }
    fn get_text(ctx: *anyopaque, a: std.mem.Allocator, id: []const u8, _: ?u32) anyerror!?[]u8 {
        if (std.mem.eql(u8, id, "s1")) return try a.dupe(u8, from(ctx).screen);
        if (std.mem.eql(u8, id, "big")) return try a.dupe(u8, from(ctx).big_text);
        // Answered with the id itself, to tell one request's answer from
        // another's.
        if (std.mem.startsWith(u8, id, "echo:")) return try a.dupe(u8, id);
        return null;
    }
    fn agent_state(ctx: *anyopaque, a: std.mem.Allocator, _: []const u8) anyerror!?[]u8 {
        const self = from(ctx);
        if (self.busy_until_ms) |until| {
            if (self.clock_ms.?.* < until) return try a.dupe(u8, "{\"agentState\":\"running\"}");
        }
        return try a.dupe(u8, "{\"agentState\":\"idle\"}");
    }
    fn spawn_result(_: *anyopaque, a: std.mem.Allocator, _: u32) anyerror!?[]u8 {
        return try a.dupe(u8, "{\"pending\":true}");
    }
    fn send_text(ctx: *anyopaque, id: []const u8, data: []const u8) bool {
        if (!std.mem.eql(u8, id, "s1")) return false;
        from(ctx).sent.appendSlice(t.allocator, data) catch return false;
        return true;
    }
    fn send_keys(_: *anyopaque, _: []const u8, _: []const key_names.Spec) control_mod.SendKeysResult {
        return .ok;
    }
    fn spawn(_: *anyopaque, _: []const u8, _: []const u8, _: control_mod.SpawnOptions) ?u32 {
        return 7;
    }
    fn iface(self: *FakeControl) control_mod.Control {
        return .{ .ctx = self, .vtable = &.{
            .list_panes = list_panes,
            .get_text = get_text,
            .send_text = send_text,
            .send_keys = send_keys,
            .ui_state = ui_state,
            .spawn = spawn,
            .agent_state = agent_state,
            .spawn_result = spawn_result,
        } };
    }
};

/// A relay and the one device (session key "ws-a-key") behind it.
const FakeNet = struct {
    clock_ms: i64 = 1_000_000,
    control: FakeControl = .{},
    host: remote_host.Core = undefined,
    /// The device is connected to the relay.
    host_online: bool = true,
    relay: enum { ok, down, unsupported, full } = .ok,
    /// `RELAY_KEY` of the relay.
    relay_key: []const u8 = "",
    wires: std.ArrayListUnmanaged(*FakeWire) = .empty,
    next_peer: u32 = 1,
    connects: usize = 0,
    /// `ctl-open` frames that reached the relay.
    opens: usize = 0,

    /// Guards the net, its wires, the control and the device, for the tests
    /// that use them from several threads. Taken by a wire's own functions
    /// and by `now`; a test that touches the net while requests are running
    /// takes it itself.
    mutex: app_io.Mutex = .{},
    arrived: app_io.Condition = .{},
    /// Requests run on threads of their own: a wire with nothing to deliver
    /// waits instead of moving the clock, which only the test moves.
    threads: bool = false,
    /// With `threads`: a wire with nothing to deliver keeps its reader.
    stall: bool = false,
    /// The longest any `receive` was asked to wait.
    longest_receive_ms: u32 = 0,

    const session_key = "ws-a-key";
    const grants = [_]remote_host.Grant{
        remote_host.Grant.init("laptop-b", laptop_key, .write),
        remote_host.Grant.init("tablet", tablet_key, .read),
    };

    /// Call on the net's final address: the host keeps pointers into it.
    fn start(self: *FakeNet, mode: remote_host.Mode) void {
        self.host = .{
            .allocator = t.allocator,
            .control = self.control.iface(),
            .sink = .{ .ctx = self, .send_fn = hostSend },
            .lookup = .{ .ctx = self, .find_fn = findGrant },
            .device_name = "ws-a",
            .mode = mode,
        };
        self.control.clock_ms = &self.clock_ms;
    }

    fn deinit(self: *FakeNet) void {
        self.host.deinit();
        self.control.sent.deinit(t.allocator);
        self.wires.deinit(t.allocator);
    }

    fn clock(self: *FakeNet) Clock {
        return .{ .ctx = self, .now_fn = now };
    }

    fn now(ctx: ?*anyopaque) i64 {
        const self: *FakeNet = @ptrCast(@alignCast(ctx.?));
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.clock_ms;
    }

    /// How many requests the device holds. For a test with threads.
    fn held(self: *FakeNet) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.host.heldCount();
    }

    /// Real time, bounded: true once the device holds `count` requests.
    fn holds(self: *FakeNet, count: usize) bool {
        var waited: usize = 0;
        while (waited < 5000) : (waited += 1) {
            if (self.held() == count) return true;
            app_io.sleep(std.time.ns_per_ms);
        }
        return false;
    }

    fn setStall(self: *FakeNet, stall: bool) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.stall = stall;
        self.arrived.broadcast();
    }

    /// A tenth of a second passes and the device looks at what it holds.
    /// For a test with threads, after it has changed what the device sees.
    fn look(self: *FakeNet) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.clock_ms += remote_host_poll_ms;
        self.host.pollWaits(self.clock_ms);
    }

    fn findGrant(_: *anyopaque, key_id: remote_crypto.KeyId) ?remote_host.Grant {
        for (grants) |grant| {
            if (std.mem.eql(u8, &remote_crypto.keyId(grant.key), &key_id)) return grant;
        }
        return null;
    }

    /// The host's frames go to the controller their `peer` names.
    fn hostSend(ctx: *anyopaque, message: []const u8) bool {
        const self: *FakeNet = @ptrCast(@alignCast(ctx));
        var parsed = remote_frame.parse(t.allocator, message) catch return true;
        defer parsed.deinit();
        for (self.wires.items) |wire| {
            if (wire.connected and std.mem.eql(u8, wire.peer(), parsed.frame.peer())) wire.deliver(message);
        }
        return true;
    }

    /// The device drops off the relay and comes back, as after a restart:
    /// every controller hears both, and the device knows no session.
    fn restartHost(self: *FakeNet) void {
        self.host.linkDown();
        for (self.wires.items) |wire| {
            if (!wire.connected) continue;
            wire.deliver("{\"type\":\"peer-status\",\"wisptermConnected\":false}");
            wire.deliver("{\"type\":\"peer-status\",\"wisptermConnected\":true}");
        }
    }

    fn wireFactory(self: *FakeNet) WireFactory {
        return .{ .ctx = self, .create_fn = createWire };
    }

    fn createWire(ctx: ?*anyopaque, allocator: std.mem.Allocator) error{OutOfMemory}!Wire {
        const self: *FakeNet = @ptrCast(@alignCast(ctx.?));
        self.mutex.lock();
        defer self.mutex.unlock();
        const wire = try allocator.create(FakeWire);
        errdefer allocator.destroy(wire);
        wire.* = .{ .net = self };
        _ = std.mem.print(&wire.peer_buf, "{x:0>8}", .{self.next_peer}) catch unreachable;
        self.next_peer += 1;
        try self.wires.append(t.allocator, wire);
        return wire.iface();
    }
};

const FakeWire = struct {
    net: *FakeNet,
    peer_buf: [8]u8 = undefined,
    connected: bool = false,
    /// A thread is in `receive`.
    receiving: bool = false,
    interrupted: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// The relay has closed the connection; the link has yet to find out.
    cut: bool = false,
    /// The session key dialled is the device's.
    reaches_host: bool = false,
    inbox: std.ArrayListUnmanaged([]u8) = .empty,
    /// Held back instead of delivered, to stand for an answer that is late.
    held: std.ArrayListUnmanaged([]u8) = .empty,
    hold: bool = false,
    /// Every send fails from now on.
    fail_send: bool = false,
    /// Called instead of passing a frame to the host.
    script: ?*const fn (wire: *FakeWire, message: []const u8) void = null,
    pings: usize = 0,
    closes: usize = 0,

    fn peer(self: *const FakeWire) []const u8 {
        return &self.peer_buf;
    }

    fn from(ctx: *anyopaque) *FakeWire {
        return @ptrCast(@alignCast(ctx));
    }

    fn iface(self: *FakeWire) Wire {
        return .{ .ctx = self, .vtable = &.{
            .connect = lockedConnect,
            .send = lockedSend,
            .receive = lockedReceive,
            .close = lockedClose,
            .interrupt = interrupt,
            .destroy = lockedDestroy,
        } };
    }

    // What the link calls: the functions below, with the net to itself.
    // They also hold the link to what `Wire` asks of it: nothing but a send
    // while a thread is waiting in `receive`.
    fn lockedConnect(ctx: *anyopaque, address: Address) ConnectError!void {
        const net = from(ctx).net;
        net.mutex.lock();
        defer net.mutex.unlock();
        std.debug.assert(!from(ctx).receiving);
        return connect(ctx, address);
    }
    fn lockedSend(ctx: *anyopaque, message: []const u8) bool {
        const net = from(ctx).net;
        net.mutex.lock();
        defer net.mutex.unlock();
        return send(ctx, message);
    }
    fn lockedReceive(ctx: *anyopaque, timeout_ms: u32) Received {
        const self = from(ctx);
        const net = self.net;
        net.mutex.lock();
        defer net.mutex.unlock();
        std.debug.assert(!self.receiving);
        self.receiving = true;
        defer self.receiving = false;
        net.longest_receive_ms = @max(net.longest_receive_ms, timeout_ms);
        return receive(ctx, timeout_ms);
    }
    fn lockedClose(ctx: *anyopaque) void {
        const net = from(ctx).net;
        net.mutex.lock();
        defer net.mutex.unlock();
        std.debug.assert(!from(ctx).receiving);
        close(ctx);
    }
    fn lockedDestroy(ctx: *anyopaque) void {
        const net = from(ctx).net;
        net.mutex.lock();
        defer net.mutex.unlock();
        std.debug.assert(!from(ctx).receiving);
        destroy(ctx);
    }

    fn deliver(self: *FakeWire, message: []const u8) void {
        const copy = t.allocator.dupe(u8, message) catch @panic("oom");
        const list = if (self.hold) &self.held else &self.inbox;
        list.append(t.allocator, copy) catch @panic("oom");
        self.net.arrived.broadcast();
    }

    /// Let the held answers through.
    fn release(self: *FakeWire) void {
        self.hold = false;
        for (self.held.items) |message| self.inbox.append(t.allocator, message) catch @panic("oom");
        self.held.clearRetainingCapacity();
    }

    fn clear(self: *FakeWire) void {
        for (self.inbox.items) |message| t.allocator.free(message);
        self.inbox.clearRetainingCapacity();
        for (self.held.items) |message| t.allocator.free(message);
        self.held.clearRetainingCapacity();
    }

    fn connect(ctx: *anyopaque, address: Address) ConnectError!void {
        const self = from(ctx);
        if (self.interrupted.load(.acquire)) return error.Unreachable;
        if (!std.mem.startsWith(u8, address.server_url, "https://")) return error.BadUrl;
        switch (self.net.relay) {
            .ok => {},
            .down => return error.Unreachable,
            .unsupported => return error.NotSupported,
            .full => return error.Full,
        }
        if (!std.mem.eql(u8, address.relay_key, self.net.relay_key)) return error.KeyRefused;
        self.net.connects += 1;
        self.connected = true;
        self.cut = false;
        self.reaches_host = std.mem.eql(u8, address.session_key, FakeNet.session_key);
        self.deliver(if (self.hostOnline())
            "{\"type\":\"peer-status\",\"wisptermConnected\":true}"
        else
            "{\"type\":\"peer-status\",\"wisptermConnected\":false}");
    }

    fn hostOnline(self: *const FakeWire) bool {
        return self.reaches_host and self.net.host_online;
    }

    fn send(ctx: *anyopaque, message: []const u8) bool {
        const self = from(ctx);
        if (!self.connected or self.cut or self.fail_send) return false;
        if (std.mem.eql(u8, message, ping_message)) {
            self.pings += 1;
            self.deliver("{\"type\":\"pong\"}");
            return true;
        }
        if (std.mem.indexOf(u8, message, "\"type\":\"ctl-open\"") != null) self.net.opens += 1;
        if (self.script) |script| {
            script(self, message);
            return true;
        }
        if (!self.hostOnline()) {
            self.deliver("{\"type\":\"peer-status\",\"wisptermConnected\":false}");
            return true;
        }
        // The relay writes the connection's own id into the frame.
        std.debug.assert(message[message.len - 1] == '}');
        const stamped = t.allocator.print("{s},\"peer\":\"{s}\"}}", .{ message[0 .. message.len - 1], self.peer() }) catch @panic("oom");
        defer t.allocator.free(stamped);
        self.net.host.handleMessage(self.net.clock_ms, stamped);
        return true;
    }

    fn receive(ctx: *anyopaque, timeout_ms: u32) Received {
        const self = from(ctx);
        if (self.interrupted.load(.acquire) or !self.connected) return .closed;
        if (self.inbox.items.len != 0) return .{ .message = self.inbox.orderedRemove(0) };
        if (self.cut) return .closed;
        if (self.net.threads) {
            // Only real time passes, and little of it: the caller asks again.
            while (true) {
                self.net.arrived.timedWait(&self.net.mutex, 2 * std.time.ns_per_ms) catch {};
                if (self.interrupted.load(.acquire) or !self.connected) return .closed;
                if (self.inbox.items.len != 0) return .{ .message = self.inbox.orderedRemove(0) };
                if (!self.net.stall) return .timeout;
            }
        }
        // Nothing has arrived. While the device holds a request its worker
        // looks at it every 100 ms, so time passes in those steps and an
        // answer may be there at the next call; otherwise nothing will come
        // and the wait runs out.
        const holding = self.hostOnline() and self.net.host.heldCount() != 0;
        self.net.clock_ms += if (holding) @min(timeout_ms, remote_host_poll_ms) else timeout_ms;
        if (holding) self.net.host.pollWaits(self.net.clock_ms);
        return .timeout;
    }

    fn close(ctx: *anyopaque) void {
        const self = from(ctx);
        self.closes += 1;
        self.clear();
        if (self.connected and self.hostOnline()) {
            const closed = t.allocator.print("{{\"type\":\"ctl-peer-closed\",\"peer\":\"{s}\"}}", .{self.peer()}) catch @panic("oom");
            defer t.allocator.free(closed);
            self.net.host.handleMessage(self.net.clock_ms, closed);
        }
        self.connected = false;
    }

    /// Without the net's lock: shutdown may begin under a send.
    fn interrupt(ctx: *anyopaque) void {
        const self = from(ctx);
        self.interrupted.store(true, .release);
        self.net.arrived.broadcast();
    }

    fn destroy(ctx: *anyopaque) void {
        const self = from(ctx);
        self.clear();
        self.inbox.deinit(t.allocator);
        self.held.deinit(t.allocator);
        for (self.net.wires.items, 0..) |wire, i| {
            if (wire == self) {
                _ = self.net.wires.swapRemove(i);
                break;
            }
        }
        t.allocator.destroy(self);
    }
};

fn targetFor(key: remote_crypto.Key) peers_mod.Target {
    return .{ .name = "ws-a", .server_url = "https://relay.test", .session_key = FakeNet.session_key, .key = key };
}

const laptop_target = targetFor(laptop_key);
const tablet_target = targetFor(tablet_key);

/// A link over a fake wire of `net`.
const LinkRig = struct {
    link: Link,
    wire: *FakeWire,

    fn init(net: *FakeNet) LinkRig {
        const wire = net.wireFactory().create_fn(net, t.allocator) catch @panic("oom");
        return .{
            .link = .{ .allocator = t.allocator, .wire = wire, .clock = net.clock() },
            .wire = @ptrCast(@alignCast(wire.ctx)),
        };
    }

    fn deinit(self: *LinkRig) void {
        self.link.deinit();
    }

    /// The reply line of one request; fails the test on a failure.
    fn ok(self: *LinkRig, target: *const peers_mod.Target, req: protocol.Request) ![]u8 {
        return switch (try self.run(target, req)) {
            .reply => |reply| reply,
            .failure => |failure| {
                std.debug.print("unexpected failure: {s}\n", .{@tagName(failure)});
                return error.TestUnexpectedResult;
            },
        };
    }

    fn fail(self: *LinkRig, target: *const peers_mod.Target, req: protocol.Request) !Failure {
        return switch (try self.run(target, req)) {
            .reply => |reply| {
                t.allocator.free(reply);
                return error.TestUnexpectedResult;
            },
            .failure => |failure| failure,
        };
    }

    /// Send a request and do not wait for its answer.
    fn send(self: *LinkRig, flight: *Link.Flight, target: *const peers_mod.Target, req: protocol.Request) !void {
        const line = try protocol.encodeRequest(t.allocator, req);
        defer t.allocator.free(line);
        if (self.link.launch(flight, target, line, protocol.requestHoldMs(t.allocator, line))) |failure| {
            std.debug.print("unexpected failure: {s}\n", .{@tagName(failure)});
            return error.TestUnexpectedResult;
        }
    }

    /// The reply line of a request sent with `send`.
    fn answer(self: *LinkRig, flight: *Link.Flight) ![]u8 {
        return switch (self.link.land(flight, t.allocator)) {
            .reply => |reply| reply,
            .failure => |failure| {
                std.debug.print("unexpected failure: {s}\n", .{@tagName(failure)});
                return error.TestUnexpectedResult;
            },
        };
    }

    /// How a request sent with `send` failed.
    fn lose(self: *LinkRig, flight: *Link.Flight) !Failure {
        return switch (self.link.land(flight, t.allocator)) {
            .reply => |reply| {
                t.allocator.free(reply);
                return error.TestUnexpectedResult;
            },
            .failure => |failure| failure,
        };
    }

    fn run(self: *LinkRig, target: *const peers_mod.Target, req: protocol.Request) !Outcome {
        const line = try protocol.encodeRequest(t.allocator, req);
        defer t.allocator.free(line);
        return self.link.request(t.allocator, target, line, protocol.requestHoldMs(t.allocator, line));
    }
};

test "the first request connects and proves the pairing; later ones reuse the session" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    const panes = try rig.ok(&laptop_target, .{ .cmd = .panes });
    defer t.allocator.free(panes);
    try t.expectEqualStrings("{\"ok\":true,\"result\":{\"tabs\":[]}}\n", panes);

    const status = rig.link.status();
    try t.expect(status.connected);
    try t.expectEqualStrings("ws-a", status.device());
    try t.expectEqual(protocol.Access.write, status.access);
    try t.expectEqual(@as(?Failure, null), status.last_failure);

    const sent = try rig.ok(&laptop_target, .{ .cmd = .send_text, .id = "s1", .data = "make test\n" });
    defer t.allocator.free(sent);
    try t.expectEqualStrings("{\"ok\":true}\n", sent);
    try t.expectEqualStrings("make test\n", net.control.sent.items);

    const text = try rig.ok(&laptop_target, .{ .cmd = .get_text, .id = "s1" });
    defer t.allocator.free(text);
    try t.expectEqualStrings("{\"ok\":true,\"result\":\"screen\"}\n", text);

    try t.expectEqual(@as(usize, 1), net.connects);
    try t.expectEqual(@as(usize, 1), net.opens);
}

test "what the device refuses comes back as its reply, not as a link failure" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    // The tablet is paired read-only.
    const refused = try rig.ok(&tablet_target, .{ .cmd = .send_text, .id = "s1", .data = "rm -rf build\n" });
    defer t.allocator.free(refused);
    try t.expectEqualStrings("{\"ok\":false,\"error\":\"forbidden: remote access is read-only\"}\n", refused);
    try t.expectEqual(@as(usize, 0), net.control.sent.items.len);
    try t.expectEqual(protocol.Access.read, rig.link.status().access);

    const missing = try rig.ok(&tablet_target, .{ .cmd = .get_text, .id = "nope" });
    defer t.allocator.free(missing);
    try t.expectEqualStrings("{\"ok\":false,\"error\":\"surface not found\"}\n", missing);
}

test "a response in several fragments is put back together exactly" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    // Three fragments, the last one short; no byte repeats at a regular
    // distance, so a fragment in the wrong place shows.
    const big = try t.allocator.alloc(u8, remote_frame.max_fragment_plain * 2 + 12345);
    defer t.allocator.free(big);
    for (big, 0..) |*b, i| b.* = "abcdefghijklmnopqrstuvwxyz0123456789"[(i * 7 + i / 97) % 36];
    net.control.big_text = big;

    const reply = try rig.ok(&laptop_target, .{ .cmd = .get_text, .id = "big" });
    defer t.allocator.free(reply);
    var resp = try protocol.parseResponse(t.allocator, reply);
    defer resp.deinit();
    try t.expect(resp.ok);
    try t.expectEqualSlices(u8, big, resp.result_text.?);

    // The session is still in step afterwards.
    const after = try rig.ok(&laptop_target, .{ .cmd = .panes });
    defer t.allocator.free(after);
    try t.expectEqual(@as(usize, 1), net.opens);
}

test "relay failures are told apart, and the next request dials again" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    net.relay = .down;
    try t.expectEqual(Failure.relay_unreachable, try rig.fail(&laptop_target, .{ .cmd = .panes }));
    net.relay = .unsupported;
    try t.expectEqual(Failure.relay_unsupported, try rig.fail(&laptop_target, .{ .cmd = .panes }));
    net.relay = .full;
    try t.expectEqual(Failure.relay_full, try rig.fail(&laptop_target, .{ .cmd = .panes }));
    try t.expectEqual(@as(?Failure, .relay_full), rig.link.status().last_failure);
    try t.expect(!rig.link.status().connected);

    // The key is the target's own: a corrected pairing connects.
    net.relay = .ok;
    net.relay_key = "relay-key";
    try t.expectEqual(Failure.relay_key_refused, try rig.fail(&laptop_target, .{ .cmd = .panes }));
    var with_key = laptop_target;
    with_key.relay_key = "relay-key";
    t.allocator.free(try rig.ok(&with_key, .{ .cmd = .panes }));
    net.relay_key = "";

    var bad_url = laptop_target;
    bad_url.server_url = "gopher://relay.test";
    try t.expectEqual(Failure.bad_relay_url, try rig.fail(&bad_url, .{ .cmd = .panes }));

    net.relay = .ok;
    const reply = try rig.ok(&laptop_target, .{ .cmd = .panes });
    defer t.allocator.free(reply);
    try t.expectEqual(@as(?Failure, null), rig.link.status().last_failure);
}

test "a device that is not on the relay is offline, without waiting; it is found once it is back" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    net.host_online = false;
    const before = net.clock_ms;
    try t.expectEqual(Failure.device_offline, try rig.fail(&laptop_target, .{ .cmd = .panes }));
    try t.expectEqual(before, net.clock_ms);
    // Asked again while it is still away: the relay says so again.
    try t.expectEqual(Failure.device_offline, try rig.fail(&laptop_target, .{ .cmd = .panes }));

    net.host_online = true;
    const reply = try rig.ok(&laptop_target, .{ .cmd = .panes });
    defer t.allocator.free(reply);
    // The relay connection was kept all along.
    try t.expectEqual(@as(usize, 1), net.connects);

    // A session key no device is using looks the same.
    var other = laptop_target;
    other.session_key = "nobody";
    try t.expectEqual(Failure.device_offline, try rig.fail(&other, .{ .cmd = .panes }));
}

test "a device that does not know the key, or has control off, is given up on after five seconds" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    const stranger = targetFor(stranger_key);
    const before = net.clock_ms;
    try t.expectEqual(Failure.pairing_rejected, try rig.fail(&stranger, .{ .cmd = .send_text, .id = "s1", .data = "x" }));
    try t.expectEqual(handshake_timeout_ms, net.clock_ms - before);
    try t.expectEqual(@as(usize, 0), net.control.sent.items.len);

    net.host.setMode(.off);
    try t.expectEqual(Failure.pairing_rejected, try rig.fail(&laptop_target, .{ .cmd = .panes }));

    // Switched on again, the same link works.
    net.host.setMode(.read);
    const reply = try rig.ok(&laptop_target, .{ .cmd = .panes });
    defer t.allocator.free(reply);
    try t.expectEqual(protocol.Access.read, rig.link.status().access);
}

test "the handshake reports a busy device and a version it does not speak" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();

    // Four controllers hold the device's four sessions.
    var others: [remote_host.max_sessions]LinkRig = undefined;
    for (&others) |*other| {
        other.* = LinkRig.init(&net);
        const reply = try other.ok(&laptop_target, .{ .cmd = .panes });
        t.allocator.free(reply);
    }
    defer for (&others) |*other| other.deinit();

    var rig = LinkRig.init(&net);
    defer rig.deinit();
    try t.expectEqual(Failure.device_busy, try rig.fail(&laptop_target, .{ .cmd = .panes }));

    // One leaves; there is room again.
    others[0].link.reset();
    const reply = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(reply);

    rig.link.reset();
    rig.wire.script = struct {
        fn answer(wire: *FakeWire, _: []const u8) void {
            wire.deliver("{\"type\":\"ctl-error\",\"peer\":\"00000001\",\"code\":\"unsupported-version\"}");
        }
    }.answer;
    try t.expectEqual(Failure.unsupported_version, try rig.fail(&laptop_target, .{ .cmd = .panes }));
}

test "an answer to the handshake that does not open under the key is not a session" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    // Someone on the relay answers in the device's place, without the key.
    rig.wire.script = struct {
        fn answer(wire: *FakeWire, _: []const u8) void {
            const forged = remote_crypto.seal(t.allocator, testKey(77), remote_crypto.Aad.ack().slice(), "{\"device\":\"ws-a\",\"access\":\"write\"}") catch @panic("oom");
            defer t.allocator.free(forged);
            const frame = remote_frame.encode(t.allocator, .{ .open_ack = .{ .peer = "00000001", .nh = @splat(9), .data = forged } }) catch @panic("oom");
            defer t.allocator.free(frame);
            wire.deliver(frame);
        }
    }.answer;
    try t.expectEqual(Failure.bad_handshake, try rig.fail(&laptop_target, .{ .cmd = .send_text, .id = "s1", .data = "x" }));
    try t.expect(!rig.link.status().connected);
    try t.expectEqual(@as(usize, 0), net.control.sent.items.len);
}

test "a device that restarted is asked for a new session before the next request goes out" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    const first = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(first);

    net.restartHost();
    const sent = try rig.ok(&laptop_target, .{ .cmd = .send_text, .id = "s1", .data = "once\n" });
    t.allocator.free(sent);
    try t.expectEqualStrings("once\n", net.control.sent.items);
    try t.expectEqual(@as(usize, 2), net.opens);
    try t.expectEqual(@as(usize, 1), net.connects);
}

test "the device names its run in the handshake; after a restart it is another" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    net.host.instance = "0123456789abcdef".*;
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    net.host_online = false;
    _ = try rig.fail(&laptop_target, .{ .cmd = .panes });
    try t.expect(!rig.link.status().reached);
    net.host_online = true;

    t.allocator.free(try rig.ok(&laptop_target, .{ .cmd = .panes }));
    try t.expect(rig.link.status().reached);
    try t.expectEqualStrings("0123456789abcdef", &rig.link.status().instance.?);

    // Contact lost and made again, with the same run.
    rig.link.reset();
    try t.expectEqualStrings("0123456789abcdef", &rig.link.status().instance.?);
    t.allocator.free(try rig.ok(&laptop_target, .{ .cmd = .panes }));
    try t.expectEqualStrings("0123456789abcdef", &rig.link.status().instance.?);

    net.host.instance = "fedcba9876543210".*;
    net.restartHost();
    t.allocator.free(try rig.ok(&laptop_target, .{ .cmd = .panes }));
    try t.expectEqualStrings("fedcba9876543210", &rig.link.status().instance.?);

    // An older WispTerm in its place does not say.
    net.host.instance = null;
    net.restartHost();
    t.allocator.free(try rig.ok(&laptop_target, .{ .cmd = .panes }));
    try t.expectEqual(@as(?protocol.Instance, null), rig.link.status().instance);
}

test "a run's name that is not one is ignored, not refused" {
    var session: Link.Session = .{ .key = laptop_key, .access = .read };
    try t.expect(parseGrant(t.allocator, "{\"device\":\"ws\",\"access\":\"write\",\"instance\":\"short\"}", &session));
    try t.expect(parseGrant(t.allocator, "{\"device\":\"ws\",\"access\":\"write\",\"instance\":7}", &session));
    try t.expectEqual(@as(?protocol.Instance, null), session.instance);
    try t.expectEqual(protocol.Access.write, session.access);
}

test "a session the device ended on its own fails one request, which is not sent twice" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    const first = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(first);

    // The device forgets the session without a word (its own idle timeout).
    net.host.linkDown();
    try t.expectEqual(Failure.session_reset, try rig.fail(&laptop_target, .{ .cmd = .send_text, .id = "s1", .data = "once\n" }));
    try t.expectEqual(@as(usize, 0), net.control.sent.items.len);
    try t.expect(!rig.link.status().connected);

    // Run again by the caller, it goes through on a new session.
    const again = try rig.ok(&laptop_target, .{ .cmd = .send_text, .id = "s1", .data = "once\n" });
    t.allocator.free(again);
    try t.expectEqualStrings("once\n", net.control.sent.items);
    try t.expectEqual(@as(usize, 2), net.opens);
}

test "an answer that does not come in time fails the request and ends the connection" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    const first = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(first);

    rig.wire.hold = true;
    const before = net.clock_ms;
    try t.expectEqual(Failure.timed_out, try rig.fail(&laptop_target, .{ .cmd = .send_text, .id = "s1", .data = "slow\n" }));
    try t.expectEqual(request_timeout_ms, net.clock_ms - before);
    try t.expectEqual(protocol.ErrorCode.timeout, Failure.timed_out.code().?);
    // It did run on the device: the caller was told only that no answer came.
    try t.expectEqualStrings("slow\n", net.control.sent.items);
    // The late answer has nowhere to arrive, and the device was told to
    // forget the session.
    try t.expect(!rig.link.connected);
    try t.expect(!rig.link.status().connected);
    try t.expectEqual(@as(usize, 1), rig.wire.closes);
    for (&net.host.sessions) |*slot| try t.expect(slot.* == null);

    // The next request starts over: new connection, new session, number 1.
    rig.wire.hold = false;
    const text = try rig.ok(&laptop_target, .{ .cmd = .get_text, .id = "s1" });
    defer t.allocator.free(text);
    try t.expectEqualStrings("{\"ok\":true,\"result\":\"screen\"}\n", text);
    try t.expectEqual(@as(usize, 2), net.connects);
    try t.expectEqual(@as(usize, 2), net.opens);
    // Nothing was sent a second time.
    try t.expectEqualStrings("slow\n", net.control.sent.items);
}

test "control switched off under a live session: one timeout, then the reason" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    const first = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(first);

    // The device says nothing to anyone once control is off.
    net.host.setMode(.off);
    try t.expectEqual(Failure.timed_out, try rig.fail(&laptop_target, .{ .cmd = .panes }));
    const before = net.clock_ms;
    try t.expectEqual(Failure.pairing_rejected, try rig.fail(&laptop_target, .{ .cmd = .panes }));
    try t.expectEqual(handshake_timeout_ms, net.clock_ms - before);

    net.host.setMode(.write);
    const again = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(again);
}

test "a connection that drops under a request loses it; nothing is sent again" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    const first = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(first);

    // The request reaches the device, the answer never comes back.
    rig.wire.script = struct {
        fn cutAfter(wire: *FakeWire, message: []const u8) void {
            const stamped = t.allocator.print("{s},\"peer\":\"{s}\"}}", .{ message[0 .. message.len - 1], wire.peer() }) catch @panic("oom");
            defer t.allocator.free(stamped);
            wire.net.host.handleMessage(wire.net.clock_ms, stamped);
            wire.clear();
            wire.cut = true;
        }
    }.cutAfter;
    try t.expectEqual(Failure.connection_lost, try rig.fail(&laptop_target, .{ .cmd = .send_text, .id = "s1", .data = "once\n" }));
    try t.expectEqualStrings("once\n", net.control.sent.items);
    try t.expect(!rig.link.connected);

    rig.wire.script = null;
    const again = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(again);
    try t.expectEqual(@as(usize, 2), net.connects);
    // Still typed exactly once.
    try t.expectEqualStrings("once\n", net.control.sent.items);
}

test "a send that fails, or a device that leaves mid-request, is a lost connection" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    const first = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(first);

    rig.wire.fail_send = true;
    try t.expectEqual(Failure.connection_lost, try rig.fail(&laptop_target, .{ .cmd = .panes }));
    try t.expect(!rig.link.connected);
    rig.wire.fail_send = false;

    const second = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(second);
    rig.wire.script = struct {
        fn hostLeaves(wire: *FakeWire, _: []const u8) void {
            wire.deliver("{\"type\":\"peer-status\",\"wisptermConnected\":false}");
        }
    }.hostLeaves;
    try t.expectEqual(Failure.connection_lost, try rig.fail(&laptop_target, .{ .cmd = .panes }));
    // The relay connection itself is fine; only the session is gone.
    try t.expect(rig.link.connected);
    try t.expect(!rig.link.status().connected);
}

/// Answers every request with one scripted `ctl-res`, sealed under the key a
/// real handshake with `nh` = 9… gives.
const Impostor = struct {
    var mode: enum { tampered, wrong_part, future_seq, reflected, oversized, unterminated } = .tampered;

    fn answer(wire: *FakeWire, message: []const u8) void {
        var parsed = remote_frame.parse(t.allocator, message) catch @panic("bad frame");
        defer parsed.deinit();
        switch (parsed.frame) {
            .open => |open| {
                const nh: remote_crypto.HandshakeNonce = @splat(9);
                session_key = remote_crypto.deriveSessionKey(laptop_key, open.nc, nh);
                const grant = remote_crypto.seal(t.allocator, session_key, remote_crypto.Aad.ack().slice(), "{\"device\":\"ws-a\",\"access\":\"write\"}") catch @panic("oom");
                defer t.allocator.free(grant);
                send(wire, .{ .open_ack = .{ .peer = "00000001", .nh = nh, .data = grant } });
            },
            .req => |req| {
                const reply = "{\"ok\":true}\n";
                switch (mode) {
                    .tampered => {
                        const sealed = remote_crypto.seal(t.allocator, session_key, remote_crypto.Aad.response(req.seq, 0).slice(), reply) catch @panic("oom");
                        defer t.allocator.free(sealed);
                        sealed[sealed.len - 1] ^= 1;
                        send(wire, .{ .res = .{ .peer = "00000001", .seq = req.seq, .data = sealed } });
                    },
                    .wrong_part => {
                        const sealed = remote_crypto.seal(t.allocator, session_key, remote_crypto.Aad.response(req.seq, 1).slice(), reply) catch @panic("oom");
                        defer t.allocator.free(sealed);
                        send(wire, .{ .res = .{ .peer = "00000001", .seq = req.seq, .part = 1, .data = sealed } });
                    },
                    .future_seq => {
                        const sealed = remote_crypto.seal(t.allocator, session_key, remote_crypto.Aad.response(req.seq + 1, 0).slice(), reply) catch @panic("oom");
                        defer t.allocator.free(sealed);
                        send(wire, .{ .res = .{ .peer = "00000001", .seq = req.seq + 1, .data = sealed } });
                    },
                    // An honest answer, only without the line end.
                    .unterminated => {
                        const sealed = remote_crypto.seal(t.allocator, session_key, remote_crypto.Aad.response(req.seq, 0).slice(), "{\"ok\":true}") catch @panic("oom");
                        defer t.allocator.free(sealed);
                        send(wire, .{ .res = .{ .peer = "00000001", .seq = req.seq, .data = sealed } });
                    },
                    // The request itself, sent back as if it were the answer.
                    .reflected => send(wire, .{ .res = .{ .peer = "00000001", .seq = req.seq, .data = req.data } }),
                    .oversized => {
                        const piece = t.allocator.alloc(u8, remote_frame.max_fragment_plain) catch @panic("oom");
                        defer t.allocator.free(piece);
                        @memset(piece, 'x');
                        var part: u32 = 0;
                        while (part <= max_response_bytes / remote_frame.max_fragment_plain) : (part += 1) {
                            const sealed = remote_crypto.seal(t.allocator, session_key, remote_crypto.Aad.response(req.seq, part).slice(), piece) catch @panic("oom");
                            defer t.allocator.free(sealed);
                            send(wire, .{ .res = .{ .peer = "00000001", .seq = req.seq, .part = part, .last = false, .data = sealed } });
                        }
                    },
                }
            },
            else => {},
        }
    }

    var session_key: remote_crypto.Key = undefined;

    fn send(wire: *FakeWire, frame: remote_frame.Frame) void {
        const encoded = remote_frame.encode(t.allocator, frame) catch @panic("oom");
        defer t.allocator.free(encoded);
        wire.deliver(encoded);
    }
};

test "a response that is not the answer to the request ends the session" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();

    inline for (.{ .tampered, .wrong_part, .future_seq, .reflected, .oversized }) |mode| {
        var rig = LinkRig.init(&net);
        defer rig.deinit();
        rig.wire.script = Impostor.answer;
        Impostor.mode = mode;
        try t.expectEqual(Failure.bad_response, try rig.fail(&laptop_target, .{ .cmd = .panes }));
        try t.expect(!rig.link.status().connected);
        // The connection goes too: more of that answer may be on its way.
        try t.expect(!rig.link.connected);
        try t.expectEqual(@as(usize, 1), rig.wire.closes);

        // An honest answer on a new connection is believed again.
        rig.wire.script = null;
        const reply = try rig.ok(&laptop_target, .{ .cmd = .panes });
        t.allocator.free(reply);
    }
}

test "a reply is always one line, whatever the device left off" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    rig.wire.script = Impostor.answer;
    Impostor.mode = .unterminated;
    const reply = try rig.ok(&laptop_target, .{ .cmd = .panes });
    defer t.allocator.free(reply);
    try t.expectEqualStrings("{\"ok\":true}\n", reply);
}

/// A relay that puts an error about request 7 of some earlier session in
/// front of whatever the device answers.
const StaleError = struct {
    fn pass(wire: *FakeWire, message: []const u8) void {
        Impostor.send(wire, .{ .err = .{ .peer = "00000001", .seq = 7, .code = .busy } });
        const stamped = t.allocator.print("{s},\"peer\":\"{s}\"}}", .{ message[0 .. message.len - 1], wire.peer() }) catch @panic("oom");
        defer t.allocator.free(stamped);
        wire.net.host.handleMessage(wire.net.clock_ms, stamped);
    }
};

test "an error that answers an earlier request is not the handshake's answer" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    rig.wire.script = StaleError.pass;
    // Not "device busy": the handshake goes on to its own answer. The request
    // after it does meet the error, and is the one that fails.
    try t.expectEqual(Failure.session_reset, try rig.fail(&laptop_target, .{ .cmd = .panes }));
    try t.expectEqual(@as(usize, 1), net.opens);
}

test "an error that arrives between requests ends the session before the next one is sent" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    const first = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(first);

    Impostor.send(rig.wire, .{ .err = .{ .peer = "00000001", .seq = 1, .code = .bad_session } });
    // Found before the request goes out, so nothing is lost: a new session,
    // and the request runs once.
    const reply = try rig.ok(&laptop_target, .{ .cmd = .send_text, .id = "s1", .data = "once\n" });
    t.allocator.free(reply);
    try t.expectEqual(@as(usize, 2), net.opens);
    try t.expectEqual(@as(usize, 1), net.connects);
    try t.expectEqualStrings("once\n", net.control.sent.items);
}

test "a session whose numbers are used up is replaced before the next request" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    const first = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(first);

    rig.link.session.?.seq.last = remote_crypto.max_seq;
    const reply = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(reply);
    try t.expectEqual(@as(usize, 2), net.opens);
    try t.expectEqual(@as(u64, 1), rig.link.session.?.seq.last);
}

test "a heartbeat that cannot be sent closes the link" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    const first = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(first);

    rig.wire.fail_send = true;
    net.clock_ms += heartbeat_interval_ms;
    rig.link.tick();
    try t.expect(!rig.link.connected);
    try t.expectEqual(@as(usize, 1), rig.wire.closes);
}

test "check proves the pairing and nothing more; presence needs no pairing" {
    var net: FakeNet = .{};
    net.start(.read);
    defer net.deinit();
    const wires = net.wireFactory();
    const clock = net.clock();

    const found = check(t.allocator, wires, clock, &laptop_target);
    try t.expectEqualStrings("ws-a", found.connected.device());
    try t.expectEqual(protocol.Access.read, found.connected.access);
    // Nobody was in control, and the session went with the connection.
    try t.expect(!net.host.inUse());
    try t.expectEqual(@as(u8, 0), net.host.open_failures);

    var stranger = laptop_target;
    stranger.key = testKey(99);
    try t.expectEqual(Failure.pairing_rejected, check(t.allocator, wires, clock, &stranger).failure);

    const relay: Address = .{ .server_url = laptop_target.server_url, .session_key = FakeNet.session_key };
    try t.expect(presence(t.allocator, wires, clock, relay).online);
    net.host_online = false;
    try t.expect(!presence(t.allocator, wires, clock, relay).online);
    try t.expectEqual(Failure.device_offline, check(t.allocator, wires, clock, &laptop_target).failure);
    net.relay = .unsupported;
    try t.expectEqual(Failure.relay_unsupported, presence(t.allocator, wires, clock, relay).failure);
}

test "an idle link sends heartbeats and is closed after ten minutes; the device is told" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    const first = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(first);
    var controllers: [remote_host.max_sessions]remote_host.ControllerInfo = undefined;
    try t.expectEqual(@as(usize, 1), net.host.controllers(&controllers));

    rig.link.tick();
    try t.expectEqual(@as(usize, 0), rig.wire.pings);

    net.clock_ms += heartbeat_interval_ms;
    rig.link.tick();
    try t.expectEqual(@as(usize, 1), rig.wire.pings);
    rig.link.tick();
    try t.expectEqual(@as(usize, 1), rig.wire.pings);
    // The pong does not pile up, and a session survives heartbeats.
    net.clock_ms += heartbeat_interval_ms;
    rig.link.tick();
    try t.expectEqual(@as(usize, 2), rig.wire.pings);
    try t.expect(rig.wire.inbox.items.len <= 1);
    try t.expect(rig.link.status().connected);

    net.clock_ms += idle_timeout_ms;
    rig.link.tick();
    try t.expect(!rig.link.connected);
    try t.expectEqual(@as(usize, 1), rig.wire.closes);
    for (&net.host.sessions) |*slot| try t.expect(slot.* == null);

    // Used again, it simply connects again.
    const again = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(again);
    try t.expectEqual(@as(usize, 2), net.connects);
}

test "a heartbeat finds out that the relay closed the connection" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    const first = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(first);
    rig.wire.cut = true;
    rig.link.tick();
    try t.expect(!rig.link.connected);
    try t.expect(!rig.link.status().connected);
}

test "a device paired again with a new key starts over on a new connection" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    const first = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(first);
    try t.expectEqual(protocol.Access.write, rig.link.status().access);

    const second = try rig.ok(&tablet_target, .{ .cmd = .panes });
    t.allocator.free(second);
    try t.expectEqual(protocol.Access.read, rig.link.status().access);
    try t.expectEqual(@as(usize, 2), net.connects);
    try t.expectEqual(@as(usize, 2), net.opens);
}

// ---- manager tests ----

/// The pairing file of the controller, in memory.

// ---- held requests ----

fn waitIdle(wait_ms: u32) protocol.Request {
    return .{ .cmd = .agent_state, .id = "s1", .wait_ms = wait_ms, .until = &.{"idle"} };
}

test "a held request is answered when the device has what it waits for, past the usual time limit" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    const first = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(first);

    // The agent works for 18 s: longer than any plain request may take.
    const before = net.clock_ms;
    net.control.busy_until_ms = before + 18_000;
    const reply = try rig.ok(&laptop_target, waitIdle(20_000));
    defer t.allocator.free(reply);
    try t.expectEqualStrings("{\"ok\":true,\"result\":{\"agentState\":\"idle\"},\"matched\":true}\n", reply);
    try t.expectEqual(@as(i64, 18_000), net.clock_ms - before);
    try t.expect(net.clock_ms - before > request_timeout_ms);

    // One request, one answer: the session is intact and goes on counting.
    try t.expect(rig.link.status().connected);
    try t.expectEqual(@as(usize, 1), net.opens);
    const next = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(next);
    try t.expectEqual(@as(u64, 3), rig.link.session.?.seq.last);
}

test "a held request whose time runs out on the device comes back unmatched, in time" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    const before = net.clock_ms;
    net.control.busy_until_ms = before + 3_600_000;
    const reply = try rig.ok(&laptop_target, waitIdle(4_000));
    defer t.allocator.free(reply);
    try t.expectEqualStrings("{\"ok\":true,\"result\":{\"agentState\":\"running\"},\"matched\":false}\n", reply);
    try t.expectEqual(@as(i64, 4_000), net.clock_ms - before);
    try t.expect(rig.link.status().connected);
    try t.expect(rig.link.last_failure == null);
}

test "a held request the device never answers times out after the hold and the usual limit together" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    const first = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(first);

    // The device answers at once here (the agent is idle), but the answer is
    // lost on the way.
    rig.wire.hold = true;
    const before = net.clock_ms;
    try t.expectEqual(Failure.timed_out, try rig.fail(&laptop_target, waitIdle(20_000)));
    try t.expectEqual(request_timeout_ms + 20_000, net.clock_ms - before);
    try t.expect(!rig.link.connected);

    // The time added is the hold a device would honour, not whatever number
    // the line carries.
    rig.wire.hold = false;
    const again = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(again);
    rig.wire.hold = true;
    const then = net.clock_ms;
    const line = "{\"token\":\"\",\"cmd\":\"agent-state\",\"id\":\"s1\",\"waitMs\":3600000,\"until\":[\"idle\"]}\n";
    const outcome = rig.link.request(t.allocator, &laptop_target, line, 3_600_000);
    try t.expectEqual(Failure.timed_out, outcome.failure);
    try t.expectEqual(request_timeout_ms + protocol.max_wait_ms, net.clock_ms - then);
}

test "a time without a condition is no hold: the usual limit applies" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    const first = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(first);
    rig.wire.hold = true;
    const before = net.clock_ms;
    try t.expectEqual(Failure.timed_out, try rig.fail(&laptop_target, .{ .cmd = .agent_state, .id = "s1", .wait_ms = 20_000 }));
    try t.expectEqual(request_timeout_ms, net.clock_ms - before);
}

test "a device that goes away under a held request loses it" {
    const Leaving = struct {
        fn onSend(wire: *FakeWire, message: []const u8) void {
            // The request reaches the device, which then drops off the relay.
            wire.script = null;
            _ = FakeWire.send(wire, message);
            wire.net.host_online = false;
            wire.net.host.linkDown();
            wire.deliver("{\"type\":\"peer-status\",\"wisptermConnected\":false}");
        }
    };
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    const first = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(first);
    net.control.busy_until_ms = net.clock_ms + 3_600_000;
    rig.wire.script = Leaving.onSend;
    const before = net.clock_ms;
    try t.expectEqual(Failure.connection_lost, try rig.fail(&laptop_target, waitIdle(20_000)));
    // Told at once, not after the hold.
    try t.expectEqual(before, net.clock_ms);
    try t.expectEqual(@as(usize, 0), net.host.heldCount());
}

// ---- several requests in flight ----
// One thread is enough to show where every answer goes: `launch` sends a
// request without waiting, `land` waits for its answer.

const far_off_ms: i64 = 3_600_000;

test "a request sent while the device holds another is answered at once; the held one still gets its answer" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    const before = net.clock_ms;
    net.control.busy_until_ms = before + 18_000;
    var wait: Link.Flight = .{};
    try rig.send(&wait, &laptop_target, waitIdle(20_000));
    try t.expectEqual(@as(usize, 1), net.host.heldCount());

    // Nothing waits behind it: these go out and are answered straight away.
    var panes: Link.Flight = .{};
    try rig.send(&panes, &laptop_target, .{ .cmd = .panes });
    const listed = try rig.answer(&panes);
    defer t.allocator.free(listed);
    try t.expectEqualStrings("{\"ok\":true,\"result\":{\"tabs\":[]}}\n", listed);
    const typed = try rig.ok(&laptop_target, .{ .cmd = .send_text, .id = "s1", .data = "ls\n" });
    defer t.allocator.free(typed);
    try t.expectEqualStrings("{\"ok\":true}\n", typed);
    try t.expectEqualStrings("ls\n", net.control.sent.items);
    try t.expectEqual(before, net.clock_ms);
    try t.expectEqual(@as(usize, 1), net.host.heldCount());

    const idle = try rig.answer(&wait);
    defer t.allocator.free(idle);
    try t.expectEqualStrings("{\"ok\":true,\"result\":{\"agentState\":\"idle\"},\"matched\":true}\n", idle);
    try t.expectEqual(@as(i64, 18_000), net.clock_ms - before);

    // All on the one session, numbered in the order sent.
    try t.expectEqual(@as(usize, 1), net.connects);
    try t.expectEqual(@as(usize, 1), net.opens);
    try t.expectEqual(@as(u64, 3), rig.link.session.?.seq.last);
    try t.expect(rig.link.flights == null);
}

test "an answer read while another request is waited for is kept for the one that asked" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    net.control.busy_until_ms = net.clock_ms + 2_000;
    var wait: Link.Flight = .{};
    try rig.send(&wait, &laptop_target, waitIdle(20_000));
    var text: Link.Flight = .{};
    try rig.send(&text, &laptop_target, .{ .cmd = .get_text, .id = "s1" });
    // Its answer has arrived and nobody has read it yet. Sending another
    // request leaves it where it is.
    try t.expectEqual(@as(usize, 1), rig.wire.inbox.items.len);
    var panes: Link.Flight = .{};
    try rig.send(&panes, &laptop_target, .{ .cmd = .panes });
    try t.expectEqual(@as(usize, 2), rig.wire.inbox.items.len);

    // Waiting for the held one takes in the others' answers on the way.
    const idle = try rig.answer(&wait);
    defer t.allocator.free(idle);
    try t.expectEqualStrings("{\"ok\":true,\"result\":{\"agentState\":\"idle\"},\"matched\":true}\n", idle);

    // Those answers are there already: nothing is read for them.
    rig.wire.cut = true;
    const listed = try rig.answer(&panes);
    defer t.allocator.free(listed);
    try t.expectEqualStrings("{\"ok\":true,\"result\":{\"tabs\":[]}}\n", listed);
    const screen = try rig.answer(&text);
    defer t.allocator.free(screen);
    try t.expectEqualStrings("{\"ok\":true,\"result\":\"screen\"}\n", screen);
    rig.wire.cut = false;
}

test "the parts of two answers that arrive mixed are each put back together" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    const big = try t.allocator.alloc(u8, remote_frame.max_fragment_plain * 2 + 4321);
    defer t.allocator.free(big);
    for (big, 0..) |*b, i| b.* = "abcdefghijklmnopqrstuvwxyz0123456789"[(i * 7 + i / 97) % 36];
    net.control.big_text = big;

    const first = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(first);

    rig.wire.hold = true;
    var one: Link.Flight = .{};
    try rig.send(&one, &laptop_target, .{ .cmd = .get_text, .id = "big" });
    var two: Link.Flight = .{};
    try rig.send(&two, &laptop_target, .{ .cmd = .get_text, .id = "big" });

    // Three parts each, as sent: 1a 1b 1c 2a 2b 2c. They arrive 1a 2a 1b 2b
    // 1c 2c.
    const frames = rig.wire.held.items;
    try t.expectEqual(@as(usize, 6), frames.len);
    var mixed: [6][]u8 = undefined;
    for ([_]usize{ 0, 3, 1, 4, 2, 5 }, 0..) |from, to| mixed[to] = frames[from];
    @memcpy(frames, &mixed);
    rig.wire.release();

    inline for (.{ &two, &one }) |flight| {
        const reply = try rig.answer(flight);
        defer t.allocator.free(reply);
        var resp = try protocol.parseResponse(t.allocator, reply);
        defer resp.deinit();
        try t.expect(resp.ok);
        try t.expectEqualSlices(u8, big, resp.result_text.?);
    }
    try t.expect(rig.link.connected);
}

test "an answer that does not come in time ends the connection, and with it what else was in flight" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    const first = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(first);

    rig.wire.hold = true;
    const before = net.clock_ms;
    var slow: Link.Flight = .{};
    try rig.send(&slow, &laptop_target, .{ .cmd = .send_text, .id = "s1", .data = "slow\n" });
    net.clock_ms += 5_000;
    net.control.busy_until_ms = net.clock_ms + far_off_ms;
    var wait: Link.Flight = .{};
    try rig.send(&wait, &laptop_target, waitIdle(20_000));

    // The thread reading is the one with time left; the limit that runs out
    // is the other's, fifteen seconds after it was sent.
    try t.expectEqual(Failure.connection_lost, try rig.lose(&wait));
    try t.expectEqual(request_timeout_ms, net.clock_ms - before);
    try t.expectEqual(Failure.timed_out, try rig.lose(&slow));
    try t.expect(!rig.link.connected);
    try t.expectEqual(@as(usize, 1), rig.wire.closes);
    // The device was told, and holds nothing for a controller that left.
    try t.expectEqual(@as(usize, 0), net.host.heldCount());

    rig.wire.hold = false;
    net.control.busy_until_ms = null;
    const again = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(again);
    try t.expectEqual(@as(usize, 2), net.connects);
}

test "a device that leaves the relay takes every request in flight with it" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    net.control.busy_until_ms = net.clock_ms + far_off_ms;
    var one: Link.Flight = .{};
    try rig.send(&one, &laptop_target, waitIdle(20_000));
    var two: Link.Flight = .{};
    try rig.send(&two, &laptop_target, waitIdle(20_000));
    try t.expectEqual(@as(usize, 2), net.host.heldCount());

    net.host_online = false;
    net.host.linkDown();
    rig.wire.deliver("{\"type\":\"peer-status\",\"wisptermConnected\":false}");
    const before = net.clock_ms;
    try t.expectEqual(Failure.connection_lost, try rig.lose(&one));
    try t.expectEqual(Failure.connection_lost, try rig.lose(&two));
    // Told at once; the relay connection itself is fine.
    try t.expectEqual(before, net.clock_ms);
    try t.expect(rig.link.connected);
    try t.expect(rig.link.session == null);
}

test "a device that has ended the session says so once, and every request in flight is told" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    net.control.busy_until_ms = net.clock_ms + far_off_ms;
    var wait: Link.Flight = .{};
    try rig.send(&wait, &laptop_target, waitIdle(20_000));

    // The device starts over without the relay noticing: it knows no session
    // when the next request reaches it.
    net.host.linkDown();
    var panes: Link.Flight = .{};
    try rig.send(&panes, &laptop_target, .{ .cmd = .panes });
    try t.expectEqual(Failure.session_reset, try rig.lose(&wait));
    try t.expectEqual(Failure.session_reset, try rig.lose(&panes));
    try t.expect(rig.link.connected);

    const again = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(again);
    try t.expectEqual(@as(usize, 1), net.connects);
    try t.expectEqual(@as(usize, 2), net.opens);
}

test "an answer to a request nobody is waiting for ends the connection for all in flight" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    net.control.busy_until_ms = net.clock_ms + far_off_ms;
    var wait: Link.Flight = .{};
    try rig.send(&wait, &laptop_target, waitIdle(20_000));
    var other: Link.Flight = .{};
    try rig.send(&other, &laptop_target, waitIdle(20_000));

    // Sealed under the session's own key, so it is no forgery: it is only
    // not the answer to anything that was asked.
    const sealed = try remote_crypto.seal(t.allocator, rig.link.session.?.key, remote_crypto.Aad.response(9, 0).slice(), "{\"ok\":true}\n");
    defer t.allocator.free(sealed);
    const stray = try remote_frame.encode(t.allocator, .{ .res = .{ .peer = rig.wire.peer(), .seq = 9, .data = sealed } });
    defer t.allocator.free(stray);
    rig.wire.deliver(stray);

    try t.expectEqual(Failure.bad_response, try rig.lose(&other));
    try t.expectEqual(Failure.bad_response, try rig.lose(&wait));
    try t.expect(!rig.link.connected);
    try t.expectEqual(@as(usize, 1), rig.wire.closes);
}

test "a device paired again while a request is in flight: that request is lost, the next uses the new pairing" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    net.control.busy_until_ms = net.clock_ms + far_off_ms;
    var wait: Link.Flight = .{};
    try rig.send(&wait, &laptop_target, waitIdle(20_000));

    // The same device and relay under another key (here: the tablet's).
    const sent = try rig.ok(&tablet_target, .{ .cmd = .send_text, .id = "s1", .data = "x" });
    defer t.allocator.free(sent);
    try t.expectEqualStrings("{\"ok\":false,\"error\":\"forbidden: remote access is read-only\"}\n", sent);
    try t.expectEqual(Failure.connection_lost, try rig.lose(&wait));
    try t.expectEqual(@as(usize, 2), net.connects);
    try t.expectEqual(@as(usize, 0), net.host.heldCount());
}

test "a session whose numbers are used up is replaced; what was in flight on it is lost" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    net.control.busy_until_ms = net.clock_ms + far_off_ms;
    var wait: Link.Flight = .{};
    try rig.send(&wait, &laptop_target, waitIdle(20_000));

    rig.link.session.?.seq.last = remote_crypto.max_seq;
    const reply = try rig.ok(&laptop_target, .{ .cmd = .panes });
    t.allocator.free(reply);
    try t.expectEqual(Failure.connection_lost, try rig.lose(&wait));
    try t.expectEqual(@as(usize, 2), net.opens);
    try t.expectEqual(@as(u64, 1), rig.link.session.?.seq.last);
    // The device is not left holding a request nobody waits for.
    try t.expectEqual(@as(usize, 0), net.host.heldCount());
}

test "what is shown of a link follows it: connected once a request is on its way, not after a reset" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    try t.expect(!rig.link.status().connected);
    net.control.busy_until_ms = net.clock_ms + far_off_ms;
    var wait: Link.Flight = .{};
    try rig.send(&wait, &laptop_target, waitIdle(20_000));
    // Not only once its answer is there, which may be half a minute away.
    try t.expect(rig.link.status().connected);
    try t.expectEqualStrings("ws-a", rig.link.status().device());

    rig.link.reset();
    try t.expect(!rig.link.status().connected);
    try t.expectEqual(Failure.connection_lost, try rig.lose(&wait));
    try t.expectEqual(@as(usize, 0), net.host.heldCount());
}

test "a request that cannot be sent loses the ones in flight as well" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    net.control.busy_until_ms = net.clock_ms + far_off_ms;
    var wait: Link.Flight = .{};
    try rig.send(&wait, &laptop_target, waitIdle(20_000));

    rig.wire.fail_send = true;
    try t.expectEqual(Failure.connection_lost, try rig.fail(&laptop_target, .{ .cmd = .panes }));
    try t.expectEqual(Failure.connection_lost, try rig.lose(&wait));
    try t.expect(!rig.link.connected);
    try t.expect(rig.link.session == null);
}

test "no heartbeat is sent, and nothing is read, on a link with a request in flight" {
    var net: FakeNet = .{};
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    net.control.busy_until_ms = net.clock_ms + far_off_ms;
    var wait: Link.Flight = .{};
    try rig.send(&wait, &laptop_target, waitIdle(25_000));

    // Longer than a heartbeat apart, and longer than the device holds it:
    // its answer is on the wire when the housekeeping pass comes.
    net.clock_ms += heartbeat_interval_ms + 1_000;
    net.host.pollWaits(net.clock_ms);
    try t.expectEqual(@as(usize, 1), rig.wire.inbox.items.len);
    rig.link.tick();
    try t.expectEqual(@as(usize, 0), rig.wire.pings);
    try t.expectEqual(@as(usize, 1), rig.wire.inbox.items.len);

    const reply = try rig.answer(&wait);
    defer t.allocator.free(reply);
    try t.expectEqualStrings("{\"ok\":true,\"result\":{\"agentState\":\"running\"},\"matched\":false}\n", reply);
}

test "the manager gives a held request the time it asks for" {
    var rig: ManagerRig = .{};
    try rig.start(&two_targets);
    defer rig.deinit();

    const before = rig.net.clock_ms;
    rig.net.control.busy_until_ms = before + 17_000;
    try rig.expectForward("ws-a", waitIdle(25_000), "{\"ok\":true,\"result\":{\"agentState\":\"idle\"},\"matched\":true}\n");
    try t.expectEqual(@as(i64, 17_000), rig.net.clock_ms - before);
}

const FakePeers = struct {
    targets: []const peers_mod.Target = &.{},
    unreadable: bool = false,

    fn lookup(self: *FakePeers) Lookup {
        return .{ .ctx = self, .load_fn = load };
    }

    fn load(ctx: ?*anyopaque, allocator: std.mem.Allocator) anyerror!peers_mod.Peers {
        const self: *FakePeers = @ptrCast(@alignCast(ctx.?));
        if (self.unreadable) return error.InvalidPeers;
        var peers = peers_mod.Peers.init(allocator);
        errdefer peers.deinit();
        for (self.targets) |target| try peers.putTarget(target);
        return peers;
    }
};

const ManagerRig = struct {
    net: FakeNet = .{},
    peers: FakePeers = .{},
    manager: *Manager = undefined,

    /// Call on the rig's final address.
    fn start(self: *ManagerRig, targets: []const peers_mod.Target) !void {
        self.net.start(.write);
        self.peers.targets = targets;
        self.manager = try Manager.create(t.allocator, .{
            .wires = self.net.wireFactory(),
            .lookup = self.peers.lookup(),
            .clock = self.net.clock(),
        });
    }

    fn deinit(self: *ManagerRig) void {
        self.manager.destroy();
        self.net.deinit();
    }

    fn forward(self: *ManagerRig, remote: []const u8, req: protocol.Request) ![]u8 {
        const line = try protocol.encodeRequest(t.allocator, req);
        defer t.allocator.free(line);
        return self.manager.forward(t.allocator, remote, line);
    }

    fn expectForward(self: *ManagerRig, remote: []const u8, req: protocol.Request, expected: []const u8) !void {
        const reply = try self.forward(remote, req);
        defer t.allocator.free(reply);
        try t.expectEqualStrings(expected, reply);
    }

    fn expectList(self: *ManagerRig, expected: []const u8) !void {
        const json = (try self.manager.listJson(t.allocator)).?;
        defer t.allocator.free(json);
        try t.expectEqualStrings(expected, json);
    }
};

const two_targets = [_]peers_mod.Target{
    laptop_target,
    .{ .name = "tablet-view", .server_url = "https://relay.test", .session_key = FakeNet.session_key, .key = tablet_key },
};

test "the manager runs a request on the device named, whatever the case of the name" {
    var rig: ManagerRig = .{};
    try rig.start(&two_targets);
    defer rig.deinit();

    try rig.expectForward("ws-a", .{ .cmd = .send_text, .id = "s1", .data = "ls\n" }, "{\"ok\":true}\n");
    try rig.expectForward("WS-A", .{ .cmd = .get_text, .id = "s1" }, "{\"ok\":true,\"result\":\"screen\"}\n");
    try t.expectEqualStrings("ls\n", rig.net.control.sent.items);
    // One link, one session, for both spellings.
    try t.expectEqual(@as(usize, 1), rig.net.connects);
    try t.expectEqual(@as(usize, 1), rig.net.opens);

    // Each device has a link of its own.
    try rig.expectForward("tablet-view", .{ .cmd = .send_text, .id = "s1", .data = "x" }, "{\"ok\":false,\"error\":\"forbidden: remote access is read-only\"}\n");
    try t.expectEqual(@as(usize, 2), rig.net.connects);
}

test "a name that is not paired is refused before anything is dialled" {
    var rig: ManagerRig = .{};
    try rig.start(&two_targets);
    defer rig.deinit();

    try rig.expectForward("ws-z", .{ .cmd = .panes }, "{\"ok\":false,\"error\":\"unknown remote device: ws-z\"}\n");
    try t.expectEqual(@as(usize, 0), rig.net.connects);
    try t.expectEqual(@as(usize, 0), rig.manager.entries.items.len);

    rig.peers.unreadable = true;
    try rig.expectForward("ws-a", .{ .cmd = .panes }, "{\"ok\":false,\"error\":\"cannot read the device pairing file\"}\n");
    try t.expect((try rig.manager.listJson(t.allocator)) == null);
}

test "a timeout is marked as one in the reply; other failures are plain errors" {
    var rig: ManagerRig = .{};
    try rig.start(&two_targets);
    defer rig.deinit();

    try rig.expectForward("ws-a", .{ .cmd = .panes }, "{\"ok\":true,\"result\":{\"tabs\":[]}}\n");
    rig.net.wires.items[0].hold = true;
    try rig.expectForward("ws-a", .{ .cmd = .panes }, "{\"ok\":false,\"error\":\"timed out waiting for the device\",\"code\":\"timeout\"}\n");
    rig.net.wires.items[0].hold = false;

    rig.net.host_online = false;
    rig.net.restartHost();
    try rig.expectForward("ws-a", .{ .cmd = .panes }, "{\"ok\":false,\"error\":\"device offline\"}\n");
}

test "remotes lists every paired device with the state of its link" {
    var rig: ManagerRig = .{};
    try rig.start(&two_targets);
    defer rig.deinit();

    try rig.expectList("{\"remotes\":[" ++
        "{\"name\":\"ws-a\",\"serverUrl\":\"https://relay.test\",\"state\":\"idle\"}," ++
        "{\"name\":\"tablet-view\",\"serverUrl\":\"https://relay.test\",\"state\":\"idle\"}]}");

    try rig.expectForward("ws-a", .{ .cmd = .panes }, "{\"ok\":true,\"result\":{\"tabs\":[]}}\n");
    rig.net.host_online = false;
    try rig.expectForward("tablet-view", .{ .cmd = .panes }, "{\"ok\":false,\"error\":\"device offline\"}\n");

    // Neither the session key nor the pairing key is shown.
    try rig.expectList("{\"remotes\":[" ++
        "{\"name\":\"ws-a\",\"serverUrl\":\"https://relay.test\",\"state\":\"connected\",\"device\":\"ws-a\",\"access\":\"write\"}," ++
        "{\"name\":\"tablet-view\",\"serverUrl\":\"https://relay.test\",\"state\":\"idle\",\"lastError\":\"device offline\"}]}");

    // A device that was unpaired is no longer listed, whatever its link did.
    rig.peers.targets = two_targets[0..1];
    try rig.expectList("{\"remotes\":[" ++
        "{\"name\":\"ws-a\",\"serverUrl\":\"https://relay.test\",\"state\":\"connected\",\"device\":\"ws-a\",\"access\":\"write\"}]}");
}

test "a sweep keeps idle links alive, closes them after ten minutes and then forgets them" {
    var rig: ManagerRig = .{};
    try rig.start(&two_targets);
    defer rig.deinit();

    try rig.expectForward("ws-a", .{ .cmd = .panes }, "{\"ok\":true,\"result\":{\"tabs\":[]}}\n");
    const wire = rig.net.wires.items[0];

    rig.net.clock_ms += heartbeat_interval_ms;
    rig.manager.sweep();
    try t.expectEqual(@as(usize, 1), wire.pings);
    try t.expect(wire.connected);

    rig.net.clock_ms += idle_timeout_ms;
    rig.manager.sweep();
    // Closed and, being unused for that long, forgotten in the same pass.
    try t.expectEqual(@as(usize, 0), rig.manager.entries.items.len);
    try t.expectEqual(@as(usize, 0), rig.net.wires.items.len);
    try rig.expectList("{\"remotes\":[" ++
        "{\"name\":\"ws-a\",\"serverUrl\":\"https://relay.test\",\"state\":\"idle\"}," ++
        "{\"name\":\"tablet-view\",\"serverUrl\":\"https://relay.test\",\"state\":\"idle\"}]}");

    try rig.expectForward("ws-a", .{ .cmd = .panes }, "{\"ok\":true,\"result\":{\"tabs\":[]}}\n");
    try t.expectEqual(@as(usize, 2), rig.net.connects);
}

test "a link that failed keeps its last error on show until it has been unused for ten minutes" {
    var rig: ManagerRig = .{};
    try rig.start(two_targets[0..1]);
    defer rig.deinit();

    rig.net.relay = .down;
    try rig.expectForward("ws-a", .{ .cmd = .panes }, "{\"ok\":false,\"error\":\"cannot reach relay\"}\n");
    rig.manager.sweep();
    try rig.expectList("{\"remotes\":[{\"name\":\"ws-a\",\"serverUrl\":\"https://relay.test\",\"state\":\"idle\",\"lastError\":\"cannot reach relay\"}]}");

    rig.net.clock_ms += idle_timeout_ms;
    rig.manager.sweep();
    try rig.expectList("{\"remotes\":[{\"name\":\"ws-a\",\"serverUrl\":\"https://relay.test\",\"state\":\"idle\"}]}");
}

test "more devices than links: the one unused longest makes room" {
    var targets: [max_links + 1]peers_mod.Target = undefined;
    var names: [max_links + 1][8]u8 = undefined;
    for (&targets, 0..) |*target, i| {
        const name = std.mem.print(&names[i], "dev-{d}", .{i}) catch unreachable;
        target.* = .{ .name = name, .server_url = "https://relay.test", .session_key = FakeNet.session_key, .key = laptop_key };
    }
    var rig: ManagerRig = .{};
    try rig.start(&targets);
    defer rig.deinit();
    // More controllers than the device has sessions: the links connect, the
    // handshakes beyond the fourth are refused. Only the links matter here.
    for (targets[0..max_links]) |target| {
        const reply = try rig.forward(target.name, .{ .cmd = .panes });
        t.allocator.free(reply);
        rig.net.clock_ms += 1;
    }
    try t.expectEqual(max_links, rig.manager.entries.items.len);

    const reply = try rig.forward(targets[max_links].name, .{ .cmd = .panes });
    t.allocator.free(reply);
    try t.expectEqual(max_links, rig.manager.entries.items.len);
    try t.expect(rig.manager.findLocked("dev-0") == null);
    try t.expect(rig.manager.findLocked("dev-1") != null);
    try t.expect(rig.manager.findLocked(targets[max_links].name) != null);
}

test "after shutdown has begun nothing is forwarded" {
    var rig: ManagerRig = .{};
    try rig.start(&two_targets);
    defer rig.deinit();

    try rig.expectForward("ws-a", .{ .cmd = .panes }, "{\"ok\":true,\"result\":{\"tabs\":[]}}\n");
    rig.manager.beginShutdown();
    try t.expect(rig.net.wires.items[0].interrupted.load(.acquire));
    try rig.expectForward("ws-a", .{ .cmd = .send_text, .id = "s1", .data = "late\n" }, "{\"ok\":false,\"error\":\"WispTerm is shutting down\"}\n");
    try t.expectEqual(@as(usize, 0), rig.net.control.sent.items.len);

    // Nor is a link made for a device that had none: nothing would cut it
    // short any more.
    try rig.expectForward("tablet-view", .{ .cmd = .panes }, "{\"ok\":false,\"error\":\"WispTerm is shutting down\"}\n");
    try t.expectEqual(@as(usize, 1), rig.net.connects);
    try t.expectEqual(@as(usize, 1), rig.manager.entries.items.len);
}

/// Shutdown begins while the request is on its way to the device.
const ShutdownUnderRequest = struct {
    var manager: *Manager = undefined;

    fn onSend(_: *FakeWire, _: []const u8) void {
        manager.beginShutdown();
    }
};

test "a request that shutdown cuts short says so, not that the connection was lost" {
    var rig: ManagerRig = .{};
    try rig.start(&two_targets);
    defer rig.deinit();

    try rig.expectForward("ws-a", .{ .cmd = .panes }, "{\"ok\":true,\"result\":{\"tabs\":[]}}\n");
    ShutdownUnderRequest.manager = rig.manager;
    rig.net.wires.items[0].script = ShutdownUnderRequest.onSend;
    try rig.expectForward("ws-a", .{ .cmd = .panes }, "{\"ok\":false,\"error\":\"WispTerm is shutting down\"}\n");
}

test "the housekeeping thread stops when the manager is destroyed" {
    var rig: ManagerRig = .{};
    try rig.start(&two_targets);
    try rig.manager.start();
    try rig.expectForward("ws-a", .{ .cmd = .panes }, "{\"ok\":true,\"result\":{\"tabs\":[]}}\n");
    rig.deinit();
}

// ---- several threads ----
// The net is in `threads` mode: its clock stands still unless the test moves
// it, so nothing here depends on how fast the threads run. Real time only
// bounds how long a test waits for something that must happen.

/// Real time, bounded: true once `flag` is set.
fn soon(flag: *const std.atomic.Value(bool)) bool {
    var waited: usize = 0;
    while (waited < 5000) : (waited += 1) {
        if (flag.load(.acquire)) return true;
        app_io.sleep(std.time.ns_per_ms);
    }
    return false;
}

/// One request to "ws-a" on a thread of its own.
const Runner = struct {
    manager: *Manager,
    line: []u8,
    reply: ?[]u8 = null,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: std.Thread = undefined,

    /// Call on the runner's final address.
    fn start(self: *Runner, manager: *Manager, req: protocol.Request) !void {
        const line = try protocol.encodeRequest(t.allocator, req);
        errdefer t.allocator.free(line);
        self.* = .{ .manager = manager, .line = line };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *Runner) void {
        self.reply = self.manager.forward(t.allocator, "ws-a", self.line) catch null;
        self.done.store(true, .release);
    }

    fn finished(self: *Runner) bool {
        return soon(&self.done);
    }

    /// A request still running (a test that failed half way) is ended by
    /// ending them all.
    fn deinit(self: *Runner) void {
        if (!self.done.load(.acquire)) self.manager.beginShutdown();
        self.thread.join();
        t.allocator.free(self.line);
        if (self.reply) |reply| t.allocator.free(reply);
    }
};

const matched_idle = "{\"ok\":true,\"result\":{\"agentState\":\"idle\"},\"matched\":true}\n";

test "a command for a device is answered while that device holds another thread's wait" {
    var rig: ManagerRig = .{};
    rig.net.threads = true;
    try rig.start(&two_targets);
    defer rig.deinit();

    rig.net.control.busy_until_ms = rig.net.clock_ms + far_off_ms;
    var wait: Runner = undefined;
    try wait.start(rig.manager, waitIdle(20_000));
    defer wait.deinit();
    try t.expect(rig.net.holds(1));
    // From here on (the handshake is over) the wire is only read for the
    // requests in flight.
    {
        rig.net.mutex.lock();
        defer rig.net.mutex.unlock();
        rig.net.longest_receive_ms = 0;
    }

    var panes: Runner = undefined;
    try panes.start(rig.manager, .{ .cmd = .panes });
    defer panes.deinit();
    try t.expect(panes.finished());
    try t.expectEqualStrings("{\"ok\":true,\"result\":{\"tabs\":[]}}\n", panes.reply.?);
    try t.expect(!wait.done.load(.acquire));
    try t.expectEqual(@as(usize, 1), rig.net.held());

    // The agent comes to rest; the device sees it at its next look.
    {
        rig.net.mutex.lock();
        defer rig.net.mutex.unlock();
        rig.net.control.busy_until_ms = null;
    }
    rig.net.look();
    try t.expect(wait.finished());
    try t.expectEqualStrings(matched_idle, wait.reply.?);
    // The reader never stayed on the wire for the 35 s the held request had:
    // it came back often enough to see every time limit and to make way.
    try t.expect(rig.net.longest_receive_ms != 0);
    try t.expect(rig.net.longest_receive_ms <= read_slice_ms);
    // One connection and one session carried both.
    try t.expectEqual(@as(usize, 1), rig.net.connects);
    try t.expectEqual(@as(usize, 1), rig.net.opens);
}

test "when the thread reading for all has its answer, one still waiting reads on" {
    var rig: ManagerRig = .{};
    rig.net.threads = true;
    try rig.start(&two_targets);
    defer rig.deinit();

    rig.net.control.busy_until_ms = rig.net.clock_ms + far_off_ms;
    // The first to wait is the one that reads the wire.
    var text: Runner = undefined;
    try text.start(rig.manager, .{ .cmd = .get_text, .id = "s1", .wait_ms = 20_000, .pattern = "DONE" });
    defer text.deinit();
    try t.expect(rig.net.holds(1));
    var idle: Runner = undefined;
    try idle.start(rig.manager, waitIdle(20_000));
    defer idle.deinit();
    try t.expect(rig.net.holds(2));

    {
        rig.net.mutex.lock();
        defer rig.net.mutex.unlock();
        rig.net.control.screen = "all DONE";
    }
    rig.net.look();
    try t.expect(text.finished());
    try t.expectEqualStrings("{\"ok\":true,\"result\":\"all DONE\",\"matched\":true}\n", text.reply.?);
    try t.expect(!idle.done.load(.acquire));

    {
        rig.net.mutex.lock();
        defer rig.net.mutex.unlock();
        rig.net.control.busy_until_ms = null;
    }
    rig.net.look();
    try t.expect(idle.finished());
    try t.expectEqualStrings(matched_idle, idle.reply.?);
}

test "shutdown ends every request in flight on a device, whichever thread waits for it" {
    var rig: ManagerRig = .{};
    rig.net.threads = true;
    try rig.start(&two_targets);
    defer rig.deinit();

    rig.net.control.busy_until_ms = rig.net.clock_ms + far_off_ms;
    var one: Runner = undefined;
    try one.start(rig.manager, waitIdle(20_000));
    defer one.deinit();
    try t.expect(rig.net.holds(1));
    var two: Runner = undefined;
    try two.start(rig.manager, waitIdle(20_000));
    defer two.deinit();
    try t.expect(rig.net.holds(2));

    rig.manager.beginShutdown();
    try t.expect(one.finished());
    try t.expect(two.finished());
    const shutting_down = "{\"ok\":false,\"error\":\"WispTerm is shutting down\"}\n";
    try t.expectEqualStrings(shutting_down, one.reply.?);
    try t.expectEqualStrings(shutting_down, two.reply.?);
}

test "requests from many threads at once each get their own answer, on one session" {
    const Worker = struct {
        manager: *Manager,
        index: usize,
        big: []const u8,
        good: usize = 0,
        thread: std.Thread = undefined,

        const rounds = 20;

        fn run(self: *@This()) void {
            for (0..rounds) |round| {
                if (self.ask(round) catch false) self.good += 1;
            }
        }

        /// Every fifth request is for the long text, in several parts; the
        /// others are answered with their own id.
        fn ask(self: *@This(), round: usize) !bool {
            var id_buf: [32]u8 = undefined;
            const long = round % 5 == 4;
            const id = if (long) "big" else try std.mem.print(&id_buf, "echo:{d}.{d}", .{ self.index, round });
            const line = try protocol.encodeRequest(t.allocator, .{ .cmd = .get_text, .id = id });
            defer t.allocator.free(line);
            const reply = try self.manager.forward(t.allocator, "ws-a", line);
            defer t.allocator.free(reply);
            var resp = try protocol.parseResponse(t.allocator, reply);
            defer resp.deinit();
            if (!resp.ok) return false;
            return std.mem.eql(u8, resp.result_text orelse return false, if (long) self.big else id);
        }
    };

    var rig: ManagerRig = .{};
    rig.net.threads = true;
    try rig.start(&two_targets);
    defer rig.deinit();

    const big = try t.allocator.alloc(u8, remote_frame.max_fragment_plain + 999);
    defer t.allocator.free(big);
    for (big, 0..) |*b, i| b.* = "abcdefghijklmnopqrstuvwxyz0123456789"[(i * 7 + i / 97) % 36];
    rig.net.control.big_text = big;

    var workers: [6]Worker = undefined;
    var started: usize = 0;
    // Joined before the rig goes, also when a thread could not be started.
    defer for (workers[0..started]) |*worker| worker.thread.join();
    for (&workers, 0..) |*worker, i| {
        worker.* = .{ .manager = rig.manager, .index = i, .big = big };
        worker.thread = try std.Thread.spawn(.{}, Worker.run, .{worker});
        started += 1;
    }
    for (workers[0..started]) |*worker| worker.thread.join();
    started = 0;

    for (&workers) |*worker| try t.expectEqual(@as(usize, Worker.rounds), worker.good);
    // The device takes the numbers in order only: one session to the end
    // means none went out of turn.
    try t.expectEqual(@as(usize, 1), rig.net.connects);
    try t.expectEqual(@as(usize, 1), rig.net.opens);
    try t.expectEqual(@as(u64, workers.len * Worker.rounds), rig.manager.entries.items[0].link.session.?.seq.last);
}

/// One request on a link, on a thread of its own.
const LinkRunner = struct {
    link: *Link,
    target: *const peers_mod.Target,
    line: []u8,
    outcome: ?Outcome = null,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: std.Thread = undefined,

    /// Call on the runner's final address.
    fn start(self: *LinkRunner, link: *Link, target: *const peers_mod.Target, req: protocol.Request) !void {
        const line = try protocol.encodeRequest(t.allocator, req);
        errdefer t.allocator.free(line);
        self.* = .{ .link = link, .target = target, .line = line };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *LinkRunner) void {
        self.outcome = self.link.request(t.allocator, self.target, self.line, protocol.requestHoldMs(t.allocator, self.line));
        self.done.store(true, .release);
    }

    fn finished(self: *LinkRunner) bool {
        return soon(&self.done);
    }

    /// A request still running (a test that failed half way) is cut short.
    fn deinit(self: *LinkRunner) void {
        if (!self.done.load(.acquire)) self.link.wire.interrupt();
        self.thread.join();
        t.allocator.free(self.line);
        if (self.outcome) |outcome| switch (outcome) {
            .reply => |reply| t.allocator.free(reply),
            .failure => {},
        };
    }
};

test "a connection is closed under the thread reading it only once that thread has let go of the wire" {
    var net: FakeNet = .{ .threads = true };
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    net.control.busy_until_ms = net.clock_ms + far_off_ms;
    var wait: LinkRunner = undefined;
    try wait.start(&rig.link, &laptop_target, waitIdle(20_000));
    defer wait.deinit();
    try t.expect(net.holds(1));

    // The device was paired again under another key: this request has to
    // close the connection the other thread is waiting on. (The wire itself
    // checks that nothing touches it while it is being read.)
    const listed = try rig.ok(&tablet_target, .{ .cmd = .panes });
    defer t.allocator.free(listed);
    try t.expectEqualStrings("{\"ok\":true,\"result\":{\"tabs\":[]}}\n", listed);

    try t.expect(wait.finished());
    try t.expectEqual(Failure.connection_lost, wait.outcome.?.failure);
    try t.expectEqual(@as(usize, 2), net.connects);
    try t.expectEqual(@as(usize, 0), net.held());
}

test "a request that arrives while another is replacing the connection waits, and goes out under its own pairing" {
    var net: FakeNet = .{ .threads = true };
    net.start(.write);
    defer net.deinit();
    var rig = LinkRig.init(&net);
    defer rig.deinit();

    net.control.busy_until_ms = net.clock_ms + far_off_ms;
    var wait: LinkRunner = undefined;
    try wait.start(&rig.link, &laptop_target, waitIdle(20_000));
    defer wait.deinit();
    try t.expect(net.holds(1));

    // The reader stays on the wire, so whoever has to close the connection
    // is kept waiting for it.
    net.setStall(true);
    defer net.setStall(false);
    var other: LinkRunner = undefined;
    try other.start(&rig.link, &tablet_target, .{ .cmd = .panes });
    defer other.deinit();
    app_io.sleep(20 * std.time.ns_per_ms);
    var typed: LinkRunner = undefined;
    try typed.start(&rig.link, &laptop_target, .{ .cmd = .send_text, .id = "s1", .data = "typed\n" });
    defer typed.deinit();
    // Long enough for both to have reached the point where they wait. Were
    // it not, the request would only arrive later, to the same end.
    app_io.sleep(50 * std.time.ns_per_ms);
    net.setStall(false);

    try t.expect(wait.finished());
    try t.expect(other.finished());
    try t.expect(typed.finished());
    try t.expectEqual(Failure.connection_lost, wait.outcome.?.failure);
    // Not on the session of the pairing that came in between (which may only
    // read), and not on a connection about to be closed.
    try t.expectEqualStrings("{\"ok\":true}\n", typed.outcome.?.reply);
    try t.expectEqualStrings("typed\n", net.control.sent.items);
    // The one in between was answered, unless the connection was replaced
    // again before it had read its answer.
    switch (other.outcome.?) {
        .reply => |reply| try t.expectEqualStrings("{\"ok\":true,\"result\":{\"tabs\":[]}}\n", reply),
        .failure => |failure| try t.expectEqual(Failure.connection_lost, failure),
    }
    try t.expectEqual(@as(usize, 3), net.connects);
}

test "running out of memory at any point of a request leaves nothing behind, and the link still works" {
    const big = try t.allocator.alloc(u8, remote_frame.max_fragment_plain + 777);
    defer t.allocator.free(big);
    for (big, 0..) |*b, i| b.* = "abcdefghijklmnopqrstuvwxyz0123456789"[(i * 7 + i / 97) % 36];
    const line = try protocol.encodeRequest(t.allocator, .{ .cmd = .get_text, .id = "big" });
    defer t.allocator.free(line);
    const panes_line = try protocol.encodeRequest(t.allocator, .{ .cmd = .panes });
    defer t.allocator.free(panes_line);

    var index: usize = 0;
    var answered = false;
    while (!answered) : (index += 1) {
        var net: FakeNet = .{};
        net.start(.write);
        defer net.deinit();
        net.control.big_text = big;
        // The link's own memory fails from the `index`th allocation on; the
        // wire's messages and the caller's reply are someone else's.
        var failing = std.testing.FailingAllocator.init(t.allocator, .{ .fail_index = index });
        const wire = try net.wireFactory().create_fn(&net, t.allocator);
        var link: Link = .{ .allocator = failing.allocator(), .wire = wire, .clock = net.clock() };
        defer link.deinit();

        switch (link.request(t.allocator, &laptop_target, line, 0)) {
            .reply => |reply| {
                defer t.allocator.free(reply);
                var resp = try protocol.parseResponse(t.allocator, reply);
                defer resp.deinit();
                try t.expectEqualSlices(u8, big, resp.result_text.?);
                answered = !failing.has_induced_failure;
            },
            // Whatever it is called (a frame that could not be read looks
            // like one that never came), the request is over.
            .failure => try t.expect(failing.has_induced_failure),
        }
        try t.expect(link.flights == null);
        try t.expect(!link.reading and !link.preparing);

        // With memory again, the next request is answered.
        failing.fail_index = std.math.maxInt(usize);
        switch (link.request(t.allocator, &laptop_target, panes_line, 0)) {
            .reply => |reply| {
                defer t.allocator.free(reply);
                try t.expectEqualStrings("{\"ok\":true,\"result\":{\"tabs\":[]}}\n", reply);
            },
            .failure => |failure| {
                std.debug.print("allocation {d}: the request after it failed: {s}\n", .{ index, @tagName(failure) });
                return error.TestUnexpectedResult;
            },
        }
    }
    // The request does allocate: the loop above had something to fail.
    try t.expect(index > 10);
}
