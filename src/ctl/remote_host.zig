//! The controlled side of ctl-over-relay: accepts sessions from paired
//! devices that arrive through the relay, opens their sealed requests, runs
//! them against the live terminals and seals the replies.
//! Spec: docs/protocols/device-control.md
//!
//!     relay client → remote_hub → Host (inbox, one worker thread)
//!                                   └─ Core (sessions, crypto, access)
//!                                        └─ dispatch.executeAs → Control
//!
//! `Core` is the whole protocol with every side effect injected (where frames
//! go, who is paired, what is audited, what time it is), so it is tested
//! without threads or files. `Host` is the shell around it: the hub calls it
//! on the relay's receive thread, where it only copies the frame into an
//! inbox; one worker thread does the rest, because a request reads terminals
//! and must never stall the relay connection.
//!
//! A request that asks to be held (`waitMs`, see long_wait.zig) is not
//! answered when it arrives: it goes into the core's wait table, and the same
//! worker looks at it every 100 ms until its condition holds or its time is
//! up. One answer either way, so a wait costs the relay one round trip rather
//! than one per poll.
//!
//! What the relay (or anyone who knows the session key) can do here is
//! limited to what an unpaired stranger can do: start a handshake that goes
//! nowhere, or send frames that fail to open. A frame that does not open
//! under a session's key ends that session; nothing in it is acted on.
const std = @import("std");
const app_io = @import("../runtime.zig");
const protocol = @import("protocol.zig");
const activity = @import("activity.zig");
const control_mod = @import("control.zig");
const dispatch = @import("dispatch.zig");
const peers_mod = @import("peers.zig");
const remote_crypto = @import("remote_crypto.zig");
const remote_frame = @import("remote_frame.zig");
const remote_audit = @import("remote_audit.zig");
const long_wait = @import("long_wait.zig");
const remote_hub = @import("../remote_hub.zig");

/// Controllers served at once. The relay admits the same number. Each
/// `wisptermctl --remote` that is running is one, so a few agents that wait
/// for something on this device take several.
pub const max_sessions: usize = 16;

/// How long a device that has hung up still counts as being in control.
/// `wisptermctl` connects for each command: without this the title bar would
/// flicker and the audit log would get a session per command.
pub const linger_ms: i64 = 30 * 1000;

/// A session with no request for this long is forgotten.
pub const idle_timeout_ms: i64 = 30 * 60 * 1000;

/// After this many failed handshakes every `ctl-open` is ignored for
/// `open_lockout_ms`. A failure is an unknown `keyId`, or a session whose
/// first request does not open: both mean the sender does not hold a pairing
/// key.
pub const open_failure_limit: u8 = 5;
pub const open_lockout_ms: i64 = 60 * 1000;

/// Requests one controller can have held at once. One more is answered at
/// once, with what its surface shows now. Every held request is looked at
/// once per `long_wait.poll_interval_ms`, all on the one worker thread.
pub const max_waits_per_session: usize = 32;
pub const max_waits: usize = 128;

/// Largest reply sent in full (43 fragments). A larger one is replaced by an
/// error, so a request for a huge scrollback cannot occupy the relay
/// connection for long.
pub const max_response_bytes: usize = 4 * 1024 * 1024;

const response_too_large = "response too large for remote control: ask for less (for example get-text with a smaller --recent)";
const chained_remote = "remote device control cannot be chained";

/// `agent-control-remote`.
pub const Mode = enum(u8) {
    /// Device control is off: every control frame is ignored, unanswered.
    off,
    read,
    write,

    /// The most a paired device may be granted, or null when control is off.
    pub fn access(self: Mode) ?protocol.Access {
        return switch (self) {
            .off => null,
            .read => .read,
            .write => .write,
        };
    }
};

/// A paired device, as much of it as a session needs.
pub const Grant = struct {
    name_buf: [peers_mod.max_name_len]u8 = undefined,
    name_len: u8 = 0,
    key: remote_crypto.Key,
    access: protocol.Access,

    pub fn init(device_name: []const u8, key: remote_crypto.Key, granted: protocol.Access) Grant {
        var grant: Grant = .{ .key = key, .access = granted };
        const len = @min(device_name.len, grant.name_buf.len);
        @memcpy(grant.name_buf[0..len], device_name[0..len]);
        grant.name_len = @intCast(len);
        return grant;
    }

    pub fn name(self: *const Grant) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

/// Who is paired: the device whose pairing key has this id, or null.
pub const Lookup = struct {
    ctx: *anyopaque,
    find_fn: *const fn (ctx: *anyopaque, key_id: remote_crypto.KeyId) ?Grant,
};

/// Where frames to controllers go. False means the frame was not queued.
pub const Sink = struct {
    ctx: *anyopaque,
    send_fn: *const fn (ctx: *anyopaque, message: []const u8) bool,
};

pub const Audit = struct {
    ctx: *anyopaque,
    record_fn: *const fn (ctx: *anyopaque, entry: remote_audit.Entry) void,
};

/// A device that is controlling this one right now.
pub const ControllerInfo = struct {
    name_buf: [peers_mod.max_name_len]u8 = undefined,
    name_len: u8 = 0,
    access: protocol.Access = .read,

    pub fn name(self: *const ControllerInfo) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

const Session = struct {
    peer_buf: [remote_frame.max_peer_len]u8 = undefined,
    peer_len: u8,
    key: remote_crypto.Key,
    /// Which pairing the session was opened under.
    key_id: remote_crypto.KeyId,
    seq: remote_crypto.Seq = .{},
    name_buf: [peers_mod.max_name_len]u8 = undefined,
    name_len: u8,
    /// The device's own grant. What a request may do is the lower of this and
    /// the mode at the time of the request.
    access: protocol.Access,
    last_active_ms: i64,
    /// Set once a request has opened: the controller holds the pairing key.
    /// Until then the session is only an answered handshake, which anyone who
    /// saw a `keyId` on the relay can produce.
    proven: bool = false,

    fn peer(self: *const Session) []const u8 {
        return self.peer_buf[0..self.peer_len];
    }

    fn name(self: *const Session) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

/// A device whose last session has just ended with the device hanging up.
const Recent = struct {
    key_id: remote_crypto.KeyId,
    info: ControllerInfo,
    until_ms: i64,
};

/// A request that is being held: answered once, when what it waits for is
/// there or when its time is up.
const Wait = struct {
    /// The session it came in on, and so where the answer goes. A session
    /// that ends takes its waits with it.
    slot: usize,
    seq: u64,
    deadline_ms: i64,
    /// Owns the request the fields below read from.
    parsed: protocol.ParsedRequest,
    condition: long_wait.Condition,
};

pub const Core = struct {
    allocator: std.mem.Allocator,
    control: control_mod.Control,
    sink: Sink,
    lookup: Lookup,
    audit: ?Audit = null,
    /// This device's name, sent to a controller in the handshake. Borrowed.
    device_name: []const u8,
    /// Sent along with it, so that a controller that lost contact can tell
    /// this WispTerm from one started since.
    instance: ?protocol.Instance = null,
    mode: Mode = .off,

    sessions: [max_sessions]?Session = @splat(null),
    /// Devices that count as in control for a little longer. None of them has
    /// a proven session.
    recent: [max_sessions]?Recent = @splat(null),
    open_failures: u8 = 0,
    locked_until_ms: ?i64 = null,
    /// Changes whenever `controllers` would answer differently.
    generation: u64 = 0,

    waits: [max_waits]?Wait = @splat(null),
    wait_count: usize = 0,
    /// When the held requests are next looked at. Meaningful while there are
    /// any.
    wait_poll_due_ms: i64 = 0,

    pub fn deinit(self: *Core) void {
        for (0..max_sessions) |i| self.removeSession(i);
    }

    /// One frame from the relay. `now_ms` is a monotonic clock.
    pub fn handleMessage(self: *Core, now_ms: i64, message: []const u8) void {
        if (self.mode == .off) return;
        var parsed = remote_frame.parse(self.allocator, message) catch return;
        defer parsed.deinit();
        switch (parsed.frame) {
            .open => |frame| self.handleOpen(now_ms, frame),
            .req => |frame| self.handleReq(now_ms, frame),
            .peer_closed => |frame| if (self.findSession(frame.peer)) |i| self.hangUp(now_ms, i),
            // What a host sends. A relay that reflects them gets no reaction.
            .open_ack, .res, .err => {},
        }
    }

    /// The relay connection dropped: no session survives it. The relay hands
    /// out peer ids per connection, so nothing ties an old session to whoever
    /// uses that id next.
    pub fn linkDown(self: *Core) void {
        for (0..max_sessions) |i| self.removeSession(i);
        for (&self.recent) |*slot| self.forget(slot);
    }

    /// Apply a changed `agent-control-remote`. Turning it off ends every
    /// session; lowering it to `read` takes effect on the next request.
    pub fn setMode(self: *Core, mode: Mode) void {
        const changed = self.mode != mode;
        self.mode = mode;
        if (mode == .off) return self.linkDown();
        if (!changed) return;
        // What `controllers` reports for a live session depends on the mode.
        for (&self.sessions) |*slot| {
            const session = if (slot.*) |*s| s else continue;
            if (session.proven) {
                self.generation += 1;
                return;
            }
        }
        for (&self.recent) |*slot| {
            if (slot.* == null) continue;
            self.generation += 1;
            return;
        }
    }

    /// The pairings changed. A session whose pairing is gone (the device was
    /// removed, or paired again under a new key) ends now rather than when it
    /// next goes idle; one whose grant changed carries on under the new one.
    pub fn recheckPairings(self: *Core) void {
        for (&self.sessions, 0..) |*slot, i| {
            const session = if (slot.*) |*s| s else continue;
            var grant = self.lookup.find_fn(self.lookup.ctx, session.key_id) orelse {
                // Told, so that a command it is waiting on ends now and not
                // when it gives up.
                var peer_buf: [remote_frame.max_peer_len]u8 = undefined;
                const peer = peer_buf[0..session.peer_len];
                @memcpy(peer, session.peer());
                self.abandon(i, peer, 0);
                continue;
            };
            remote_crypto.wipe(&grant.key);
            if (grant.access == session.access) continue;
            session.access = grant.access;
            if (session.proven) self.generation += 1;
        }
        for (&self.recent) |*slot| {
            const recent = if (slot.*) |*r| r else continue;
            var grant = self.lookup.find_fn(self.lookup.ctx, recent.key_id) orelse {
                self.forget(slot);
                continue;
            };
            remote_crypto.wipe(&grant.key);
            if (grant.access == recent.info.access) continue;
            recent.info.access = grant.access;
            self.generation += 1;
        }
    }

    /// Whether any device has a session or had one a moment ago.
    pub fn inUse(self: *const Core) bool {
        for (&self.sessions) |*slot| if (slot.* != null) return true;
        for (&self.recent) |*slot| if (slot.* != null) return true;
        return false;
    }

    pub fn expireIdle(self: *Core, now_ms: i64) void {
        for (&self.sessions, 0..) |*slot, i| {
            const last_active_ms = if (slot.*) |*session| session.last_active_ms else continue;
            if (now_ms - last_active_ms >= idle_timeout_ms) self.removeSession(i);
        }
        for (&self.recent) |*slot| {
            const until_ms = if (slot.*) |*recent| recent.until_ms else continue;
            if (now_ms >= until_ms) self.forget(slot);
        }
    }

    /// When `expireIdle` or `pollWaits` next has something to do, or null
    /// with no session.
    pub fn nextDeadlineMs(self: *const Core) ?i64 {
        var next: ?i64 = null;
        for (&self.sessions) |*slot| {
            const deadline = if (slot.*) |*session| session.last_active_ms + idle_timeout_ms else continue;
            if (next == null or deadline < next.?) next = deadline;
        }
        for (&self.recent) |*slot| {
            const deadline = if (slot.*) |*recent| recent.until_ms else continue;
            if (next == null or deadline < next.?) next = deadline;
        }
        if (self.wait_count != 0 and (next == null or self.wait_poll_due_ms < next.?)) next = self.wait_poll_due_ms;
        return next;
    }

    /// Look at every held request, if it is time to: answer the ones whose
    /// condition holds now and the ones whose time is up, keep the rest.
    pub fn pollWaits(self: *Core, now_ms: i64) void {
        if (self.wait_count == 0 or now_ms < self.wait_poll_due_ms) return;
        self.wait_poll_due_ms = now_ms + long_wait.poll_interval_ms;
        // Not `for (&self.waits)`: answering one can end its session, which
        // takes that session's other waits out of the table under the loop.
        for (0..max_waits) |i| {
            const wait = if (self.waits[i]) |*w| w else continue;
            const expired = now_ms >= wait.deadline_ms;
            const seen = long_wait.look(self.allocator, self.control, wait.parsed.value, wait.condition) catch {
                // Out of memory for a look: try again at the next one, unless
                // this was the last.
                if (expired) self.finishWait(i, null);
                continue;
            };
            defer seen.deinit(self.allocator);
            switch (seen) {
                .gone => self.finishWait(i, null),
                .seen => |found| if (found.matched or expired) self.finishWait(i, found),
            }
        }
    }

    /// How many requests are being held.
    pub fn heldCount(self: *const Core) usize {
        return self.wait_count;
    }

    /// The devices controlling this one: those with a session that has proven
    /// its key, and those that had one until `linger_ms` ago. Each once,
    /// however many sessions it has.
    pub fn controllers(self: *const Core, out: *[max_sessions]ControllerInfo) usize {
        const mode_access = self.mode.access() orelse return 0;
        var count: usize = 0;
        // By pointer throughout this file: a session holds a key, and keys
        // are not copied around the stack.
        for (&self.sessions, 0..) |*slot, i| {
            const session = if (slot.*) |*s| s else continue;
            if (!session.proven or self.provenBefore(i)) continue;
            out[count] = .{ .name_len = session.name_len, .access = session.access.min(mode_access) };
            @memcpy(out[count].name_buf[0..session.name_len], session.name());
            count += 1;
        }
        for (&self.recent) |*slot| {
            const recent = if (slot.*) |*r| r else continue;
            if (count == out.len) break;
            out[count] = recent.info;
            out[count].access = recent.info.access.min(mode_access);
            count += 1;
        }
        return count;
    }

    // ---- handshake ---------------------------------------------------------

    fn handleOpen(self: *Core, now_ms: i64, frame: remote_frame.Frame.Open) void {
        // The relay stamps every controller frame; one without a peer id did
        // not come through it and has nowhere to be answered.
        if (frame.peer.len == 0) return;
        if (self.lockedOut(now_ms)) return;

        var grant = self.lookup.find_fn(self.lookup.ctx, frame.key_id) orelse {
            // Unanswered: a stranger learns nothing, not even that device
            // control is on.
            self.noteOpenFailure(now_ms);
            return;
        };
        defer remote_crypto.wipe(&grant.key);

        if (frame.version != remote_frame.PROTOCOL_VERSION) {
            self.sendError(frame.peer, 0, .unsupported_version);
            return;
        }
        const mode_access = self.mode.access() orelse return;

        // A controller that opens again is starting over; its old session,
        // if any, ends whether or not the new handshake completes.
        const slot = self.findSession(frame.peer) orelse self.freeSlot() orelse {
            self.sendError(frame.peer, 0, .busy);
            return;
        };
        self.removeSession(slot);

        const nh = remote_crypto.randomHandshakeNonce();
        var session_key = remote_crypto.deriveSessionKey(grant.key, frame.nc, nh);
        defer remote_crypto.wipe(&session_key);

        const granted = grant.access.min(mode_access);
        if (!self.sendOpenAck(frame.peer, nh, session_key, granted)) return;

        var session: Session = .{
            .peer_len = @intCast(frame.peer.len),
            .key = session_key,
            .key_id = frame.key_id,
            .name_len = grant.name_len,
            .access = grant.access,
            .last_active_ms = now_ms,
        };
        @memcpy(session.peer_buf[0..frame.peer.len], frame.peer);
        @memcpy(session.name_buf[0..grant.name_len], grant.name());
        self.sessions[slot] = session;
    }

    fn sendOpenAck(
        self: *Core,
        peer: []const u8,
        nh: remote_crypto.HandshakeNonce,
        session_key: remote_crypto.Key,
        granted: protocol.Access,
    ) bool {
        const a = self.allocator;
        const device = std.json.Stringify.valueAlloc(a, std.json.Value{ .string = self.device_name }, .{}) catch return false;
        defer a.free(device);
        const plain = (if (self.instance) |*instance|
            a.print("{{\"device\":{s},\"access\":\"{s}\",\"instance\":\"{s}\"}}", .{ device, granted.label(), instance })
        else
            a.print("{{\"device\":{s},\"access\":\"{s}\"}}", .{ device, granted.label() })) catch return false;
        defer a.free(plain);
        const sealed = remote_crypto.seal(a, session_key, remote_crypto.Aad.ack().slice(), plain) catch return false;
        defer a.free(sealed);
        const text = remote_frame.encode(a, .{ .open_ack = .{ .peer = peer, .nh = nh, .data = sealed } }) catch return false;
        defer a.free(text);
        return self.sink.send_fn(self.sink.ctx, text);
    }

    fn lockedOut(self: *Core, now_ms: i64) bool {
        const until = self.locked_until_ms orelse return false;
        if (now_ms < until) return true;
        self.locked_until_ms = null;
        return false;
    }

    fn noteOpenFailure(self: *Core, now_ms: i64) void {
        self.open_failures += 1;
        if (self.open_failures < open_failure_limit) return;
        self.open_failures = 0;
        self.locked_until_ms = now_ms + open_lockout_ms;
    }

    // ---- requests ----------------------------------------------------------

    fn handleReq(self: *Core, now_ms: i64, frame: remote_frame.Frame.Req) void {
        if (frame.peer.len == 0) return;
        const mode_access = self.mode.access() orelse return;
        const slot = self.findSession(frame.peer) orelse {
            // No session (never opened, expired, or lost with a restart):
            // tell the controller to start over.
            self.sendError(frame.peer, frame.seq, .bad_session);
            return;
        };
        const session = &self.sessions[slot].?;

        if (!session.seq.isNext(frame.seq)) return self.failSession(now_ms, slot, frame.seq);
        const aad = remote_crypto.Aad.request(frame.seq);
        const plain = remote_crypto.open(self.allocator, session.key, aad.slice(), frame.data) catch
            return self.failSession(now_ms, slot, frame.seq);
        defer {
            // A request can carry what the user types, passwords included.
            std.crypto.secureZero(u8, plain);
            self.allocator.free(plain);
        }

        session.seq.commit();
        session.last_active_ms = now_ms;
        if (!session.proven) {
            // A device that was here a moment ago, or is here already, goes
            // on: that is neither a change nor worth another line in the log.
            const goes_on = self.inControl(session.key_id);
            session.proven = true;
            self.open_failures = 0;
            for (&self.recent) |*entry| {
                const recent = if (entry.*) |*r| r else continue;
                if (std.mem.eql(u8, &recent.key_id, &session.key_id)) entry.* = null;
            }
            if (!goes_on) {
                self.generation += 1;
                self.record(.{ .device = session.name(), .event = .{ .session = session.access.min(mode_access) } });
            }
        }

        const reply = (self.execute(now_ms, slot, frame.seq, plain, mode_access) catch {
            // Out of memory even for an error reply: the controller cannot be
            // answered, so it must not go on believing in this session.
            self.failSession(now_ms, slot, frame.seq);
            return;
        }) orelse return; // held: `pollWaits` answers it
        defer self.allocator.free(reply);
        self.sendResponse(slot, frame.seq, reply);
    }

    /// Run one opened request. An owned reply line, or null for a request
    /// that is now being held; what goes wrong with the request itself is an
    /// error *reply*.
    fn execute(self: *Core, now_ms: i64, slot: usize, seq: u64, plain: []const u8, mode_access: protocol.Access) !?[]u8 {
        const a = self.allocator;
        const session = &self.sessions[slot].?;
        var parsed = protocol.parseRequest(a, plain) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return try protocol.encodeError(a, "invalid request"),
        };
        // Cleared when the request moves into the wait table.
        var parsed_owned = true;
        defer if (parsed_owned) parsed.deinit();
        const req = parsed.value;

        // This device is the end of the line: a request that names a further
        // device must not be run here instead.
        if (req.remote.len != 0) return try protocol.encodeError(a, chained_remote);

        const granted = session.access.min(mode_access);
        if (granted.permits(req.cmd)) {
            if (long_wait.Condition.of(a, req)) |condition| {
                const seen = try long_wait.look(a, self.control, req, condition);
                defer seen.deinit(a);
                switch (seen) {
                    // Answered below, the way it would be without a wait.
                    .gone => {},
                    .seen => |found| {
                        if (!found.matched and self.hold(now_ms, slot, seq, parsed, condition)) {
                            parsed_owned = false;
                            return null;
                        }
                        // There already, or no room to hold it: the client
                        // gets what there is and asks again if it must.
                        return try long_wait.reply(a, req, found);
                    },
                }
            }
        }

        const reply = dispatch.executeAs(a, self.control, req, granted) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => try protocol.encodeError(a, "internal error"),
        };

        const result: remote_audit.Result = if (!granted.permits(req.cmd))
            .denied
        else if (std.mem.startsWith(u8, reply, "{\"ok\":true"))
            .ok
        else
            .failed;
        if (remote_audit.commandEntry(session.name(), req, result)) |entry| self.record(entry);
        return reply;
    }

    /// Put a request into the wait table. False when it has to be answered
    /// now instead: the table is full, or this controller has its share.
    fn hold(
        self: *Core,
        now_ms: i64,
        slot: usize,
        seq: u64,
        parsed: protocol.ParsedRequest,
        condition: long_wait.Condition,
    ) bool {
        var free: ?usize = null;
        var held_by_session: usize = 0;
        for (&self.waits, 0..) |*entry, i| {
            if (entry.*) |*wait| {
                if (wait.slot == slot) held_by_session += 1;
            } else if (free == null) {
                free = i;
            }
        }
        if (held_by_session >= max_waits_per_session) return false;
        const index = free orelse return false;

        self.waits[index] = .{
            .slot = slot,
            .seq = seq,
            .deadline_ms = now_ms + @as(i64, parsed.value.wait_ms),
            .parsed = parsed,
            .condition = condition,
        };
        // A wait that joins others keeps their rhythm; the first one sets it.
        if (self.wait_count == 0) self.wait_poll_due_ms = now_ms + long_wait.poll_interval_ms;
        self.wait_count += 1;
        return true;
    }

    /// Answer the held request at `index` and take it out of the table: with
    /// what was `seen`, or, with nothing seen, the way the request would be
    /// answered without a wait (its surface is gone).
    fn finishWait(self: *Core, index: usize, seen: ?long_wait.Look.Seen) void {
        // Out of the table first: sending the answer can end the session,
        // and that looks through the table.
        var wait = self.waits[index].?;
        self.waits[index] = null;
        self.wait_count -= 1;
        defer wait.parsed.deinit();

        const reply = self.waitReply(wait.parsed.value, seen) catch {
            // As in `handleReq`: a controller that cannot be answered must
            // not go on waiting on this session.
            var peer_buf: [remote_frame.max_peer_len]u8 = undefined;
            const session = &self.sessions[wait.slot].?;
            const peer = peer_buf[0..session.peer_len];
            @memcpy(peer, session.peer());
            self.abandon(wait.slot, peer, wait.seq);
            return;
        };
        defer self.allocator.free(reply);
        self.sendResponse(wait.slot, wait.seq, reply);
    }

    fn waitReply(self: *Core, req: protocol.Request, seen: ?long_wait.Look.Seen) error{OutOfMemory}![]u8 {
        const a = self.allocator;
        if (seen) |found| return long_wait.reply(a, req, found);
        return dispatch.execute(a, self.control, req) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => protocol.encodeError(a, "internal error") catch error.OutOfMemory,
        };
    }

    /// Forget the requests held for a session that is ending. They are not
    /// answered: there is no one left to answer.
    fn dropWaits(self: *Core, slot: usize) void {
        for (&self.waits) |*entry| {
            const wait = if (entry.*) |*w| w else continue;
            if (wait.slot != slot) continue;
            wait.parsed.deinit();
            entry.* = null;
            self.wait_count -= 1;
        }
    }

    fn sendResponse(self: *Core, slot: usize, seq: u64, reply: []const u8) void {
        const a = self.allocator;
        const session = &self.sessions[slot].?;
        // Copied: the session may be removed below, and `peer` with it.
        var peer_buf: [remote_frame.max_peer_len]u8 = undefined;
        const peer = peer_buf[0..session.peer_len];
        @memcpy(peer, session.peer());
        var key = session.key;
        defer remote_crypto.wipe(&key);

        var too_large: ?[]u8 = null;
        defer if (too_large) |text| a.free(text);
        var body = reply;
        if (reply.len > max_response_bytes) {
            too_large = protocol.encodeError(a, response_too_large) catch return self.abandon(slot, peer, seq);
            body = too_large.?;
        }

        const count = remote_frame.fragmentCount(body.len);
        var part: u32 = 0;
        while (part < count) : (part += 1) {
            const sent = self.sendFragment(peer, key, seq, part, part + 1 == count, remote_frame.fragment(body, part));
            // A reply with a hole in it is useless to the controller and it
            // cannot tell where the hole is.
            if (!sent) return self.abandon(slot, peer, seq);
        }
    }

    fn sendFragment(
        self: *Core,
        peer: []const u8,
        key: remote_crypto.Key,
        seq: u64,
        part: u32,
        last: bool,
        plain: []const u8,
    ) bool {
        const a = self.allocator;
        const sealed = remote_crypto.seal(a, key, remote_crypto.Aad.response(seq, part).slice(), plain) catch return false;
        defer a.free(sealed);
        const text = remote_frame.encode(a, .{ .res = .{
            .peer = peer,
            .seq = seq,
            .part = part,
            .last = last,
            .data = sealed,
        } }) catch return false;
        defer a.free(text);
        return self.sink.send_fn(self.sink.ctx, text);
    }

    /// A frame that should have opened did not (wrong number, wrong key,
    /// modified): the session is over.
    fn failSession(self: *Core, now_ms: i64, slot: usize, seq: u64) void {
        const session = &self.sessions[slot].?;
        if (!session.proven) self.noteOpenFailure(now_ms);
        var peer_buf: [remote_frame.max_peer_len]u8 = undefined;
        const peer = peer_buf[0..session.peer_len];
        @memcpy(peer, session.peer());
        self.abandon(slot, peer, seq);
    }

    /// End a session and tell its controller, as far as that is possible.
    fn abandon(self: *Core, slot: usize, peer: []const u8, seq: u64) void {
        self.removeSession(slot);
        self.sendError(peer, seq, .bad_session);
    }

    // ---- helpers -----------------------------------------------------------

    fn findSession(self: *const Core, peer: []const u8) ?usize {
        if (peer.len == 0) return null;
        for (&self.sessions, 0..) |*slot, i| {
            const session = if (slot.*) |*s| s else continue;
            if (std.mem.eql(u8, session.peer(), peer)) return i;
        }
        return null;
    }

    fn freeSlot(self: *const Core) ?usize {
        for (&self.sessions, 0..) |*slot, i| {
            if (slot.* == null) return i;
        }
        return null;
    }

    fn removeSession(self: *Core, slot: usize) void {
        if (self.sessions[slot]) |*session| {
            if (session.proven) self.generation += 1;
            remote_crypto.wipe(&session.key);
            self.sessions[slot] = null;
            self.dropWaits(slot);
        }
    }

    /// The controller at `slot` has disconnected: its session ends, but the
    /// device counts as in control a little longer.
    fn hangUp(self: *Core, now_ms: i64, slot: usize) void {
        const session = &self.sessions[slot].?;
        const key_id = session.key_id;
        const info: ?ControllerInfo = if (session.proven) info: {
            var info: ControllerInfo = .{ .name_len = session.name_len, .access = session.access };
            @memcpy(info.name_buf[0..session.name_len], session.name());
            break :info info;
        } else null;
        const generation = self.generation;
        self.removeSession(slot);
        if (info == null) return;
        // Whether another session of the device goes on or it lingers: what
        // `controllers` returns is the same as before.
        if (self.inControl(key_id)) {
            self.generation = generation;
            return;
        }
        for (&self.recent) |*entry| {
            if (entry.* != null) continue;
            entry.* = .{ .key_id = key_id, .info = info.?, .until_ms = now_ms + linger_ms };
            self.generation = generation;
            return;
        }
    }

    fn forget(self: *Core, slot: *?Recent) void {
        if (slot.* == null) return;
        slot.* = null;
        self.generation += 1;
    }

    fn inControl(self: *const Core, key_id: remote_crypto.KeyId) bool {
        for (&self.sessions) |*slot| {
            const session = if (slot.*) |*s| s else continue;
            if (session.proven and std.mem.eql(u8, &session.key_id, &key_id)) return true;
        }
        for (&self.recent) |*slot| {
            const recent = if (slot.*) |*r| r else continue;
            if (std.mem.eql(u8, &recent.key_id, &key_id)) return true;
        }
        return false;
    }

    /// Whether a session before `slot` is proven under the same pairing.
    fn provenBefore(self: *const Core, slot: usize) bool {
        const key_id = &self.sessions[slot].?.key_id;
        for (self.sessions[0..slot]) |*other| {
            const session = if (other.*) |*s| s else continue;
            if (session.proven and std.mem.eql(u8, &session.key_id, key_id)) return true;
        }
        return false;
    }

    fn sendError(self: *Core, peer: []const u8, seq: u64, code: remote_frame.ErrorCode) void {
        const text = remote_frame.encode(self.allocator, .{ .err = .{ .peer = peer, .seq = seq, .code = code } }) catch return;
        defer self.allocator.free(text);
        _ = self.sink.send_fn(self.sink.ctx, text);
    }

    fn record(self: *Core, entry: remote_audit.Entry) void {
        const audit = self.audit orelse return;
        audit.record_fn(audit.ctx, entry);
    }
};

// ---- the threaded host -----------------------------------------------------

/// Frames waiting for the worker. A full inbox drops the new frame: its
/// controller times out and, because the next frame it sends is then out of
/// sequence, starts a new session.
const max_inbox: usize = 64;

/// Called on the worker thread after the set of controlling devices changed.
pub const ChangeHook = struct {
    ctx: ?*anyopaque = null,
    notify_fn: *const fn (ctx: ?*anyopaque) void,
};

pub const Options = struct {
    /// This device's name, as the controller will see it.
    device_name: []const u8,
    mode: Mode,
    on_change: ?ChangeHook = null,
    /// Tests replace these; by default the pairing file is read and the audit
    /// log is written.
    lookup: ?Lookup = null,
    audit: ?Audit = null,
};

pub const Host = struct {
    allocator: std.mem.Allocator,
    hub: *remote_hub.Hub,
    device_name: []u8,
    on_change: ?ChangeHook,
    /// Touched by the worker thread only, once it runs.
    core: Core,
    published_generation: u64 = 0,
    /// Counts the times the published set of controllers changed, for a UI
    /// that polls: see `changeCount`.
    changes: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// The mode last asked for, for `currentMode`.
    mode_now: std.atomic.Value(Mode),

    mutex: app_io.Mutex = .{},
    condition: app_io.Condition = .{},
    inbox: std.ArrayListUnmanaged([]u8) = .empty,
    link_down_pending: bool = false,
    pending_mode: ?Mode = null,
    recheck_pending: bool = false,
    /// The pairing file as it was last seen, when it is what `core` looks
    /// devices up in. The worker's own.
    watched: ?PairingStamp = null,
    stop_requested: bool = false,
    thread: ?std.Thread = null,

    snapshot_mutex: app_io.Mutex = .{},
    snapshot: [max_sessions]ControllerInfo = undefined,
    snapshot_len: usize = 0,

    /// Registers with `hub` and starts the worker. `hub` must outlive the
    /// host; `control` is the same one the loopback server drives.
    pub fn create(
        allocator: std.mem.Allocator,
        hub: *remote_hub.Hub,
        control: control_mod.Control,
        options: Options,
    ) !*Host {
        const self = try allocator.create(Host);
        errdefer allocator.destroy(self);
        const device_name = try allocator.dupe(u8, options.device_name);
        errdefer allocator.free(device_name);

        self.* = .{
            .allocator = allocator,
            .hub = hub,
            .device_name = device_name,
            .on_change = options.on_change,
            .mode_now = std.atomic.Value(Mode).init(options.mode),
            .core = .{
                .allocator = allocator,
                .control = control,
                .sink = .{ .ctx = hub, .send_fn = hubSend },
                .lookup = options.lookup orelse .{ .ctx = self, .find_fn = fileLookup },
                .audit = options.audit orelse .{ .ctx = self, .record_fn = fileAudit },
                .device_name = device_name,
                .instance = activity.shared.instance(),
                .mode = options.mode,
            },
        };
        if (options.lookup == null) self.watched = .read(allocator);
        self.thread = try std.Thread.spawn(.{}, workerMain, .{self});
        hub.registerCtlHandler(self, onHubEvent);
        return self;
    }

    pub fn destroy(self: *Host) void {
        // First: after this the hub never enters `onHubEvent` again.
        self.hub.unregisterCtlHandler(self);
        self.mutex.lock();
        self.stop_requested = true;
        self.mutex.unlock();
        self.condition.broadcast();
        if (self.thread) |thread| thread.join();

        for (self.inbox.items) |frame| self.allocator.free(frame);
        self.inbox.deinit(self.allocator);
        self.core.deinit();
        const allocator = self.allocator;
        allocator.free(self.device_name);
        allocator.destroy(self);
    }

    /// Apply a changed `agent-control-remote`. Safe from any thread; takes
    /// effect when the worker gets to it.
    pub fn setMode(self: *Host, mode: Mode) void {
        self.mode_now.store(mode, .release);
        self.mutex.lock();
        self.pending_mode = mode;
        self.mutex.unlock();
        self.condition.signal();
    }

    /// The pairing file was changed (a device removed or paired again): have
    /// the worker end the sessions that no longer have a pairing. Safe from
    /// any thread.
    pub fn pairingsChanged(self: *Host) void {
        self.mutex.lock();
        self.recheck_pending = true;
        self.mutex.unlock();
        self.condition.signal();
    }

    /// What `agent-control-remote` amounts to right now. Safe from any thread.
    pub fn currentMode(self: *const Host) Mode {
        return self.mode_now.load(.acquire);
    }

    /// The name controllers know this device by. Fixed for the host's life.
    pub fn deviceName(self: *const Host) []const u8 {
        return self.device_name;
    }

    /// Goes up each time what `controllers` returns has changed. A UI thread
    /// keeps the last value it saw and redraws when this differs; `on_change`
    /// only has to wake it. Safe from any thread.
    pub fn changeCount(self: *const Host) u64 {
        return self.changes.load(.acquire);
    }

    /// The devices controlling this one right now. Safe from any thread.
    pub fn controllers(self: *Host, out: *[max_sessions]ControllerInfo) usize {
        self.snapshot_mutex.lock();
        defer self.snapshot_mutex.unlock();
        @memcpy(out[0..self.snapshot_len], self.snapshot[0..self.snapshot_len]);
        return self.snapshot_len;
    }

    /// Hub callback, on the relay's receive thread with the hub locked: copy
    /// and return.
    fn onHubEvent(ctx: *anyopaque, event: remote_hub.CtlEvent) void {
        const self: *Host = @ptrCast(@alignCast(ctx));
        switch (event) {
            .message => |message| {
                if (message.len > remote_frame.max_frame_bytes) return;
                const copy = self.allocator.dupe(u8, message) catch return;
                self.mutex.lock();
                defer self.mutex.unlock();
                if (self.inbox.items.len >= max_inbox) {
                    self.allocator.free(copy);
                    return;
                }
                self.inbox.append(self.allocator, copy) catch {
                    self.allocator.free(copy);
                    return;
                };
            },
            .link_down => {
                self.mutex.lock();
                defer self.mutex.unlock();
                // Whatever is still queued came over the connection that just
                // died; its answers would have nowhere to go.
                for (self.inbox.items) |frame| self.allocator.free(frame);
                self.inbox.clearRetainingCapacity();
                self.link_down_pending = true;
            },
        }
        self.condition.signal();
    }

    fn hasWorkLocked(self: *const Host) bool {
        return self.link_down_pending or self.pending_mode != null or self.recheck_pending or self.inbox.items.len != 0;
    }

    fn workerMain(self: *Host) void {
        while (true) {
            var link_down = false;
            var mode: ?Mode = null;
            var recheck = false;
            var frame: ?[]u8 = null;
            {
                self.mutex.lock();
                defer self.mutex.unlock();
                while (!self.stop_requested and !self.hasWorkLocked()) {
                    const deadline = self.core.nextDeadlineMs() orelse {
                        self.condition.wait(&self.mutex);
                        continue;
                    };
                    const now = monotonicMs();
                    // An idle session or a held request is due: fall through
                    // to see to it.
                    if (deadline <= now) break;
                    const wait_ms: u64 = @intCast(@min(deadline - now, 60 * 1000));
                    self.condition.timedWait(&self.mutex, wait_ms * std.time.ns_per_ms) catch {};
                }
                if (self.stop_requested) return;
                link_down = self.link_down_pending;
                self.link_down_pending = false;
                mode = self.pending_mode;
                self.pending_mode = null;
                recheck = self.recheck_pending;
                self.recheck_pending = false;
                if (self.inbox.items.len != 0) frame = self.inbox.orderedRemove(0);
            }

            const now = monotonicMs();
            if (link_down) self.core.linkDown();
            if (mode) |next| self.core.setMode(next);
            if (recheck or self.pairingFileChanged()) self.core.recheckPairings();
            if (frame) |message| {
                defer self.allocator.free(message);
                self.core.handleMessage(now, message);
            }
            self.core.expireIdle(now);
            self.core.pollWaits(now);
            self.publish();
        }
    }

    /// `wisptermctl unpair` changes the file without telling anyone. Looked
    /// at before each request and while one is held, so a device that was
    /// removed gets nothing more; with nobody in control there is no session
    /// to end.
    fn pairingFileChanged(self: *Host) bool {
        const before = self.watched orelse return false;
        if (!self.core.inUse()) return false;
        const now: PairingStamp = .read(self.allocator);
        if (std.meta.eql(before, now)) return false;
        self.watched = now;
        return true;
    }

    fn publish(self: *Host) void {
        if (self.core.generation == self.published_generation) return;
        self.published_generation = self.core.generation;
        {
            self.snapshot_mutex.lock();
            defer self.snapshot_mutex.unlock();
            self.snapshot_len = self.core.controllers(&self.snapshot);
        }
        _ = self.changes.fetchAdd(1, .release);
        if (self.on_change) |hook| hook.notify_fn(hook.ctx);
    }

    fn hubSend(ctx: *anyopaque, message: []const u8) bool {
        const hub: *remote_hub.Hub = @ptrCast(@alignCast(ctx));
        return hub.sendCtl(message);
    }

    /// The pairing file, read at every handshake: a pairing added or removed
    /// by hand applies to the next `ctl-open` without a restart.
    fn fileLookup(ctx: *anyopaque, key_id: remote_crypto.KeyId) ?Grant {
        const self: *Host = @ptrCast(@alignCast(ctx));
        var peers = peers_mod.read(self.allocator) catch |err| {
            std.debug.print("agent-control-remote: cannot read {s}: {}\n", .{ peers_mod.basename, err });
            return null;
        };
        defer peers.deinit();
        const entry = peers.findAccept(key_id) orelse return null;
        return Grant.init(entry.name, entry.key, entry.access);
    }

    fn fileAudit(ctx: *anyopaque, entry: remote_audit.Entry) void {
        const self: *Host = @ptrCast(@alignCast(ctx));
        remote_audit.append(self.allocator, entry) catch |err| {
            std.debug.print("agent-control-remote: cannot write {s}: {}\n", .{ remote_audit.basename, err });
        };
    }
};

/// Tells one state of the pairing file from another: it is replaced as a
/// whole each time it is written.
const PairingStamp = struct {
    inode: std.Io.File.INode = 0,
    size: u64 = 0,
    modified_ns: i96 = 0,

    /// All zero when there is no file.
    fn read(allocator: std.mem.Allocator) PairingStamp {
        const path = peers_mod.filePath(allocator) catch return .{};
        defer allocator.free(path);
        const stat = std.Io.Dir.cwd().statFile(app_io.io(), path, .{}) catch return .{};
        return .{ .inode = stat.inode, .size = stat.size, .modified_ns = stat.mtime.nanoseconds };
    }
};

fn monotonicMs() i64 {
    return @intCast(app_io.monotonicNanos() / std.time.ns_per_ms);
}

// ---- tests ----
const t = std.testing;
const key_names = @import("key_names.zig");

fn testKey(seed: u8) remote_crypto.Key {
    var key: remote_crypto.Key = undefined;
    for (&key, 0..) |*b, i| b.* = seed +% @as(u8, @intCast(i));
    return key;
}

const running_json = "{\"agentState\":\"running\"}";
const idle_json = "{\"agentState\":\"idle\"}";

/// A terminal that records what reached it.
const FakeControl = struct {
    sent: std.ArrayListUnmanaged(u8) = .empty,
    spawned: u32 = 0,
    reads: u32 = 0,
    /// What `get-text` returns for surface "big".
    big_text: []const u8 = "",
    /// What `get-text` returns for surface "s1".
    text: []const u8 = "screen",
    /// What `agent-state` returns.
    agent: []const u8 = "{\"agentState\":\"idle\"}",
    /// The surfaces have been closed.
    gone: bool = false,
    /// The agent is working, whatever `agent` says. Atomic for the tests
    /// where the host's worker thread is the one reading.
    busy: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn deinit(self: *FakeControl) void {
        self.sent.deinit(t.allocator);
    }

    fn from(ctx: *anyopaque) *FakeControl {
        return @ptrCast(@alignCast(ctx));
    }
    fn list_panes(ctx: *anyopaque, a: std.mem.Allocator) anyerror!?[]u8 {
        from(ctx).reads += 1;
        return try a.dupe(u8, "{\"tabs\":[]}");
    }
    fn ui_state(ctx: *anyopaque, a: std.mem.Allocator) anyerror!?[]u8 {
        from(ctx).reads += 1;
        return try a.dupe(u8, "{}");
    }
    fn get_text(ctx: *anyopaque, a: std.mem.Allocator, id: []const u8, _: ?u32) anyerror!?[]u8 {
        const self = from(ctx);
        self.reads += 1;
        if (self.gone) return null;
        if (std.mem.eql(u8, id, "s1")) return try a.dupe(u8, self.text);
        if (std.mem.eql(u8, id, "big")) return try a.dupe(u8, self.big_text);
        return null;
    }
    fn agent_state(ctx: *anyopaque, a: std.mem.Allocator, _: []const u8) anyerror!?[]u8 {
        const self = from(ctx);
        self.reads += 1;
        if (self.gone) return null;
        if (self.busy.load(.acquire)) return try a.dupe(u8, running_json);
        return try a.dupe(u8, self.agent);
    }
    fn spawn_result(ctx: *anyopaque, a: std.mem.Allocator, _: u32) anyerror!?[]u8 {
        from(ctx).reads += 1;
        return try a.dupe(u8, "{\"pending\":true}");
    }
    fn send_text(ctx: *anyopaque, id: []const u8, data: []const u8) bool {
        if (!std.mem.eql(u8, id, "s1")) return false;
        from(ctx).sent.appendSlice(t.allocator, data) catch return false;
        return true;
    }
    fn send_keys(ctx: *anyopaque, id: []const u8, keys: []const key_names.Spec) control_mod.SendKeysResult {
        if (!std.mem.eql(u8, id, "s1")) return .surface_not_found;
        for (keys) |_| from(ctx).sent.append(t.allocator, '^') catch return .surface_not_found;
        return .ok;
    }
    fn spawn(ctx: *anyopaque, _: []const u8, _: []const u8, _: control_mod.SpawnOptions) ?u32 {
        from(ctx).spawned += 1;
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

/// The relay as the host sees it: frames it was asked to send, in order.
const FakeSink = struct {
    frames: std.ArrayListUnmanaged([]u8) = .empty,
    /// Frames still accepted; null means all of them.
    accept_budget: ?usize = null,
    mutex: app_io.Mutex = .{},

    fn deinit(self: *FakeSink) void {
        self.clear();
        self.frames.deinit(t.allocator);
    }

    fn clear(self: *FakeSink) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.frames.items) |frame| t.allocator.free(frame);
        self.frames.clearRetainingCapacity();
    }

    fn count(self: *FakeSink) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.frames.items.len;
    }

    fn send(ctx: *anyopaque, message: []const u8) bool {
        const self: *FakeSink = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.accept_budget) |*budget| {
            if (budget.* == 0) return false;
            budget.* -= 1;
        }
        const copy = t.allocator.dupe(u8, message) catch return false;
        self.frames.append(t.allocator, copy) catch {
            t.allocator.free(copy);
            return false;
        };
        return true;
    }

    /// Remove and return the oldest frame. Caller frees.
    fn take(self: *FakeSink) ?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.frames.items.len == 0) return null;
        return self.frames.orderedRemove(0);
    }
};

const FakePeers = struct {
    grants: []const Grant = &.{},
    lookups: usize = 0,

    fn find(ctx: *anyopaque, key_id: remote_crypto.KeyId) ?Grant {
        const self: *FakePeers = @ptrCast(@alignCast(ctx));
        self.lookups += 1;
        for (self.grants) |grant| {
            if (std.mem.eql(u8, &remote_crypto.keyId(grant.key), &key_id)) return grant;
        }
        return null;
    }
};

/// Audit lines as text, at a fixed time, so tests can match them whole.
const FakeAudit = struct {
    lines: std.ArrayListUnmanaged(u8) = .empty,

    fn deinit(self: *FakeAudit) void {
        self.lines.deinit(t.allocator);
    }

    fn record(ctx: *anyopaque, entry: remote_audit.Entry) void {
        const self: *FakeAudit = @ptrCast(@alignCast(ctx));
        const line = remote_audit.formatLine(t.allocator, 0, entry) catch return;
        defer t.allocator.free(line);
        self.lines.appendSlice(t.allocator, line) catch {};
    }
};

const laptop_key = testKey(1);
const tablet_key = testKey(101);
const default_grants = [_]Grant{
    Grant.init("laptop-b", laptop_key, .write),
    Grant.init("tablet", tablet_key, .read),
};

const Rig = struct {
    control: FakeControl = .{},
    sink: FakeSink = .{},
    peers: FakePeers = .{ .grants = &default_grants },
    audit: FakeAudit = .{},
    core: Core = undefined,

    /// Call on the rig's final address: the core keeps pointers into it.
    fn start(self: *Rig, mode: Mode) void {
        self.core = .{
            .allocator = t.allocator,
            .control = self.control.iface(),
            .sink = .{ .ctx = &self.sink, .send_fn = FakeSink.send },
            .lookup = .{ .ctx = &self.peers, .find_fn = FakePeers.find },
            .audit = .{ .ctx = &self.audit, .record_fn = FakeAudit.record },
            .device_name = "ws-a",
            .mode = mode,
        };
    }

    fn deinit(self: *Rig) void {
        self.core.deinit();
        self.control.deinit();
        self.sink.deinit();
        self.audit.deinit();
    }

    fn sessionCount(self: *const Rig) usize {
        var n: usize = 0;
        for (&self.core.sessions) |*slot| {
            if (slot.* != null) n += 1;
        }
        return n;
    }

    fn controllerCount(self: *const Rig) usize {
        var out: [max_sessions]ControllerInfo = undefined;
        return self.core.controllers(&out);
    }
};

/// A paired device, doing by hand what remote_link.zig will do.
const Controller = struct {
    peer: []const u8,
    key: remote_crypto.Key,
    session_key: remote_crypto.Key = undefined,
    seq: remote_crypto.Seq = .{},

    const Answer = union(enum) {
        /// The reply line, reassembled and opened. Caller frees.
        reply: []u8,
        err: remote_frame.ErrorCode,
        silence,

        fn deinit(self: Answer) void {
            if (self == .reply) t.allocator.free(self.reply);
        }
    };

    const Handshake = union(enum) {
        /// The opened grant: `{"device":…,"access":…}`. Caller frees.
        granted: []u8,
        err: remote_frame.ErrorCode,
        silence,

        fn deinit(self: Handshake) void {
            if (self == .granted) t.allocator.free(self.granted);
        }
    };

    fn open(self: *Controller, rig: *Rig, now_ms: i64) !Handshake {
        return self.openVersion(rig, now_ms, remote_frame.PROTOCOL_VERSION);
    }

    fn openVersion(self: *Controller, rig: *Rig, now_ms: i64, version: u32) !Handshake {
        const nc = remote_crypto.randomHandshakeNonce();
        const text = try remote_frame.encode(t.allocator, .{ .open = .{
            .peer = self.peer,
            .version = version,
            .key_id = remote_crypto.keyId(self.key),
            .nc = nc,
        } });
        defer t.allocator.free(text);
        rig.core.handleMessage(now_ms, text);

        const answer = rig.sink.take() orelse return .silence;
        defer t.allocator.free(answer);
        var parsed = try remote_frame.parse(t.allocator, answer);
        defer parsed.deinit();
        try t.expectEqualStrings(self.peer, parsed.frame.peer());
        switch (parsed.frame) {
            .err => |frame| {
                try t.expectEqual(@as(u64, 0), frame.seq);
                return .{ .err = frame.code };
            },
            .open_ack => |frame| {
                self.session_key = remote_crypto.deriveSessionKey(self.key, nc, frame.nh);
                self.seq = .{};
                const grant = try remote_crypto.open(t.allocator, self.session_key, remote_crypto.Aad.ack().slice(), frame.data);
                return .{ .granted = grant };
            },
            else => return error.TestUnexpectedResult,
        }
    }

    /// Seal `line` as the next request. Caller frees.
    fn seal(self: *Controller, line: []const u8) ![]u8 {
        return self.sealAs(self.seq.next().?, line);
    }

    fn sealAs(self: *Controller, seq: u64, line: []const u8) ![]u8 {
        const sealed = try remote_crypto.seal(t.allocator, self.session_key, remote_crypto.Aad.request(seq).slice(), line);
        defer t.allocator.free(sealed);
        return remote_frame.encode(t.allocator, .{ .req = .{ .peer = self.peer, .seq = seq, .data = sealed } });
    }

    fn request(self: *Controller, rig: *Rig, now_ms: i64, line: []const u8) !Answer {
        const text = try self.seal(line);
        defer t.allocator.free(text);
        rig.core.handleMessage(now_ms, text);
        return self.collect(rig, self.seq.last);
    }

    /// Send `line` without looking for its answer. Returns its number.
    fn post(self: *Controller, rig: *Rig, now_ms: i64, line: []const u8) !u64 {
        const text = try self.seal(line);
        defer t.allocator.free(text);
        rig.core.handleMessage(now_ms, text);
        return self.seq.last;
    }

    /// Reassemble the answer to request `seq` from what the host sent.
    fn collect(self: *Controller, rig: *Rig, seq: u64) !Answer {
        var body: std.ArrayListUnmanaged(u8) = .empty;
        errdefer body.deinit(t.allocator);
        var part: u32 = 0;
        while (true) : (part += 1) {
            const answer = rig.sink.take() orelse {
                try t.expectEqual(@as(u32, 0), part); // never a reply without its last fragment
                return .silence;
            };
            defer t.allocator.free(answer);
            var parsed = try remote_frame.parse(t.allocator, answer);
            defer parsed.deinit();
            try t.expectEqualStrings(self.peer, parsed.frame.peer());
            switch (parsed.frame) {
                .err => |frame| {
                    body.deinit(t.allocator);
                    return .{ .err = frame.code };
                },
                .res => |frame| {
                    try t.expectEqual(seq, frame.seq);
                    try t.expectEqual(part, frame.part);
                    const plain = try remote_crypto.open(
                        t.allocator,
                        self.session_key,
                        remote_crypto.Aad.response(seq, part).slice(),
                        frame.data,
                    );
                    defer t.allocator.free(plain);
                    try t.expect(plain.len <= remote_frame.max_fragment_plain);
                    try body.appendSlice(t.allocator, plain);
                    if (frame.last) return .{ .reply = try body.toOwnedSlice(t.allocator) };
                },
                else => return error.TestUnexpectedResult,
            }
        }
    }
};

fn expectReply(answer: Controller.Answer, expected: []const u8) !void {
    defer answer.deinit();
    try t.expect(answer == .reply);
    try t.expectEqualStrings(expected, answer.reply);
}

fn expectError(answer: Controller.Answer, code: remote_frame.ErrorCode) !void {
    defer answer.deinit();
    try t.expect(answer == .err);
    try t.expectEqual(code, answer.err);
}

fn expectGranted(handshake: Controller.Handshake, expected: []const u8) !void {
    defer handshake.deinit();
    try t.expect(handshake == .granted);
    try t.expectEqualStrings(expected, handshake.granted);
}

const panes_line = "{\"token\":\"\",\"cmd\":\"panes\"}\n";
const panes_reply = "{\"ok\":true,\"result\":{\"tabs\":[]}}\n";
const send_text_line = "{\"token\":\"\",\"cmd\":\"send-text\",\"id\":\"s1\",\"data\":\"ls\\n\"}\n";

test "a paired device opens a session and is told this device's name and its access" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();

    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    try expectGranted(try laptop.open(&rig, 0), "{\"device\":\"ws-a\",\"access\":\"write\"}");
    var tablet: Controller = .{ .peer = "0badcafe", .key = tablet_key };
    try expectGranted(try tablet.open(&rig, 0), "{\"device\":\"ws-a\",\"access\":\"read\"}");

    // An answered handshake is not yet control: nothing has proven a key.
    try t.expectEqual(@as(usize, 2), rig.sessionCount());
    try t.expectEqual(@as(usize, 0), rig.controllerCount());
}

test "a request is opened, run against the terminals, and answered under the session key" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();

    try expectReply(try laptop.request(&rig, 1, panes_line), panes_reply);
    try expectReply(try laptop.request(&rig, 2, send_text_line), "{\"ok\":true}\n");
    try expectReply(
        try laptop.request(&rig, 3, "{\"cmd\":\"get-text\",\"id\":\"s1\"}"),
        "{\"ok\":true,\"result\":\"screen\"}\n",
    );
    try t.expectEqualStrings("ls\n", rig.control.sent.items);

    var out: [max_sessions]ControllerInfo = undefined;
    try t.expectEqual(@as(usize, 1), rig.core.controllers(&out));
    try t.expectEqualStrings("laptop-b", out[0].name());
    try t.expectEqual(protocol.Access.write, out[0].access);
}

test "what a device may do is the lower of its own grant and the mode" {
    // A read-only device under a write mode.
    {
        var rig: Rig = .{};
        rig.start(.write);
        defer rig.deinit();
        var tablet: Controller = .{ .peer = "0badcafe", .key = tablet_key };
        (try tablet.open(&rig, 0)).deinit();
        try expectReply(try tablet.request(&rig, 1, panes_line), panes_reply);
        try expectReply(
            try tablet.request(&rig, 2, send_text_line),
            "{\"ok\":false,\"error\":\"forbidden: remote access is read-only\"}\n",
        );
        try t.expectEqual(@as(usize, 0), rig.control.sent.items.len);
    }
    // A write device under a read mode.
    {
        var rig: Rig = .{};
        rig.start(.read);
        defer rig.deinit();
        var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
        try expectGranted(try laptop.open(&rig, 0), "{\"device\":\"ws-a\",\"access\":\"read\"}");
        try expectReply(
            try laptop.request(&rig, 1, "{\"cmd\":\"spawn\",\"data\":\"bash\"}"),
            "{\"ok\":false,\"error\":\"forbidden: remote access is read-only\"}\n",
        );
        try t.expectEqual(@as(u32, 0), rig.control.spawned);
        var out: [max_sessions]ControllerInfo = undefined;
        try t.expectEqual(@as(usize, 1), rig.core.controllers(&out));
        try t.expectEqual(protocol.Access.read, out[0].access);
    }
}

test "lowering the mode applies to a session that is already open" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();
    try expectReply(try laptop.request(&rig, 1, send_text_line), "{\"ok\":true}\n");

    rig.core.setMode(.read);
    try expectReply(
        try laptop.request(&rig, 2, send_text_line),
        "{\"ok\":false,\"error\":\"forbidden: remote access is read-only\"}\n",
    );
    try expectReply(try laptop.request(&rig, 3, panes_line), panes_reply);
    try t.expectEqualStrings("ls\n", rig.control.sent.items);

    rig.core.setMode(.write);
    try expectReply(try laptop.request(&rig, 4, send_text_line), "{\"ok\":true}\n");
}

test "with the mode off nothing is answered, and turning it off ends every session" {
    var rig: Rig = .{};
    rig.start(.off);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    try t.expect((try laptop.open(&rig, 0)) == .silence);
    try t.expectEqual(@as(usize, 0), rig.peers.lookups);

    rig.core.setMode(.write);
    (try laptop.open(&rig, 1)).deinit();
    try expectReply(try laptop.request(&rig, 2, panes_line), panes_reply);

    rig.core.setMode(.off);
    try t.expectEqual(@as(usize, 0), rig.sessionCount());
    try t.expect((try laptop.request(&rig, 3, send_text_line)) == .silence);
    try t.expectEqual(@as(usize, 0), rig.control.sent.items.len);

    // Back on: the old session is gone for good, the controller starts over.
    rig.core.setMode(.write);
    try expectError(try laptop.request(&rig, 4, panes_line), .bad_session);
}

test "a device that is unpaired loses its session at once; the others keep theirs" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    var tablet: Controller = .{ .peer = "e5f6a7b8", .key = tablet_key };
    (try laptop.open(&rig, 0)).deinit();
    (try tablet.open(&rig, 0)).deinit();
    try expectReply(try laptop.request(&rig, 1, panes_line), panes_reply);
    try expectReply(try tablet.request(&rig, 1, panes_line), panes_reply);
    try t.expectEqual(@as(usize, 2), rig.controllerCount());

    // Nothing changed: nothing ends.
    const generation = rig.core.generation;
    rig.core.recheckPairings();
    try t.expectEqual(@as(usize, 2), rig.sessionCount());
    try t.expectEqual(generation, rig.core.generation);

    // The laptop is removed from the pairing file.
    rig.peers.grants = default_grants[1..];
    rig.core.recheckPairings();
    // Told unasked: it may be waiting for an answer.
    try expectError(try laptop.collect(&rig, 0), .bad_session);
    try t.expectEqual(@as(usize, 1), rig.controllerCount());
    try t.expect(rig.core.generation != generation);
    try expectError(try laptop.request(&rig, 2, send_text_line), .bad_session);
    try t.expectEqual(@as(usize, 0), rig.control.sent.items.len);
    try expectReply(try tablet.request(&rig, 2, panes_line), panes_reply);

    // And it cannot open another.
    try t.expect((try laptop.open(&rig, 3)) == .silence);
}

test "a device paired again under a new key loses the session of the old key; a changed grant applies" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    var tablet: Controller = .{ .peer = "e5f6a7b8", .key = tablet_key };
    (try laptop.open(&rig, 0)).deinit();
    (try tablet.open(&rig, 0)).deinit();
    try expectReply(try laptop.request(&rig, 1, panes_line), panes_reply);
    try expectReply(
        try tablet.request(&rig, 1, send_text_line),
        "{\"ok\":false,\"error\":\"forbidden: remote access is read-only\"}\n",
    );

    // Same names; the laptop has a new key, the tablet may now write.
    const regranted = [_]Grant{
        Grant.init("laptop-b", testKey(55), .write),
        Grant.init("tablet", tablet_key, .write),
    };
    rig.peers.grants = &regranted;
    rig.core.recheckPairings();

    try expectError(try laptop.collect(&rig, 0), .bad_session);
    try expectError(try laptop.request(&rig, 2, panes_line), .bad_session);
    try expectReply(try tablet.request(&rig, 2, send_text_line), "{\"ok\":true}\n");
    var out: [max_sessions]ControllerInfo = undefined;
    try t.expectEqual(@as(usize, 1), rig.core.controllers(&out));
    try t.expectEqualStrings("tablet", out[0].name());
    try t.expectEqual(protocol.Access.write, out[0].access);
}

test "a grant changed under a live session is announced; a recheck that changes nothing is not" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var tablet: Controller = .{ .peer = "e5f6a7b8", .key = tablet_key };
    (try tablet.open(&rig, 0)).deinit();
    try expectReply(try tablet.request(&rig, 1, panes_line), panes_reply);

    const before = rig.core.generation;
    rig.core.recheckPairings();
    try t.expectEqual(before, rig.core.generation);

    const regranted = [_]Grant{
        Grant.init("laptop-b", laptop_key, .write),
        Grant.init("tablet", tablet_key, .write),
    };
    rig.peers.grants = &regranted;
    rig.core.recheckPairings();
    try t.expect(rig.core.generation != before);
    try expectReply(try tablet.request(&rig, 2, send_text_line), "{\"ok\":true}\n");
}

test "an unknown key is not answered at all" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var stranger: Controller = .{ .peer = "deadbeef", .key = testKey(200) };
    try t.expect((try stranger.open(&rig, 0)) == .silence);
    // Not even a version error, which would reveal that the device listens.
    try t.expect((try stranger.openVersion(&rig, 0, 9)) == .silence);
    try t.expectEqual(@as(usize, 0), rig.sessionCount());
}

test "a paired device that asks for another protocol version is told so" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    const handshake = try laptop.openVersion(&rig, 0, 2);
    try t.expect(handshake == .err);
    try t.expectEqual(remote_frame.ErrorCode.unsupported_version, handshake.err);
    try t.expectEqual(@as(usize, 0), rig.sessionCount());
}

test "a replayed, skipped or reordered request ends the session and runs nothing" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();

    const first = try laptop.seal(send_text_line);
    defer t.allocator.free(first);
    rig.core.handleMessage(1, first);
    try expectReply(try laptop.collect(&rig, 1), "{\"ok\":true}\n");
    try t.expectEqualStrings("ls\n", rig.control.sent.items);

    // The same frame again, as a relay could resend it.
    rig.core.handleMessage(2, first);
    try expectError(try laptop.collect(&rig, 1), .bad_session);
    try t.expectEqualStrings("ls\n", rig.control.sent.items);
    try t.expectEqual(@as(usize, 0), rig.sessionCount());

    // Whatever the controller sends next, it has to open a new session.
    try expectError(try laptop.request(&rig, 3, send_text_line), .bad_session);
    try t.expectEqualStrings("ls\n", rig.control.sent.items);

    // A gap in the numbering is refused the same way.
    (try laptop.open(&rig, 4)).deinit();
    const skipped = try laptop.sealAs(2, send_text_line);
    defer t.allocator.free(skipped);
    rig.core.handleMessage(5, skipped);
    try expectError(try laptop.collect(&rig, 2), .bad_session);
    try t.expectEqualStrings("ls\n", rig.control.sent.items);
}

test "a modified request, or one sealed for another session, ends the session" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();
    try expectReply(try laptop.request(&rig, 1, panes_line), panes_reply);

    // Sealed under a key of an earlier handshake.
    var stale = laptop;
    stale.session_key = testKey(77);
    const forged = try stale.seal(send_text_line);
    defer t.allocator.free(forged);
    rig.core.handleMessage(2, forged);
    try expectError(try laptop.collect(&rig, 2), .bad_session);
    try t.expectEqual(@as(usize, 0), rig.control.sent.items.len);
    try t.expectEqual(@as(usize, 0), rig.sessionCount());

    // One bit of the ciphertext flipped in transit.
    (try laptop.open(&rig, 3)).deinit();
    const sealed = try remote_crypto.seal(t.allocator, laptop.session_key, remote_crypto.Aad.request(1).slice(), send_text_line);
    defer t.allocator.free(sealed);
    sealed[sealed.len / 2] ^= 0x01;
    const tampered = try remote_frame.encode(t.allocator, .{ .req = .{ .peer = laptop.peer, .seq = 1, .data = sealed } });
    defer t.allocator.free(tampered);
    rig.core.handleMessage(4, tampered);
    try expectError(try laptop.collect(&rig, 1), .bad_session);
    try t.expectEqual(@as(usize, 0), rig.control.sent.items.len);
}

test "one controller cannot use another's session" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();
    var tablet: Controller = .{ .peer = "0badcafe", .key = tablet_key };
    (try tablet.open(&rig, 0)).deinit();

    // The tablet seals a write under its own session and has the relay stamp
    // it as usual: refused, it only reads.
    try expectReply(
        try tablet.request(&rig, 1, send_text_line),
        "{\"ok\":false,\"error\":\"forbidden: remote access is read-only\"}\n",
    );
    // The laptop's frame replayed under the tablet's peer id does not open
    // there, and costs the tablet its session, not the laptop.
    const laptop_frame = try laptop.seal(send_text_line);
    defer t.allocator.free(laptop_frame);
    var parsed = try remote_frame.parse(t.allocator, laptop_frame);
    defer parsed.deinit();
    const restamped = try remote_frame.encode(t.allocator, .{ .req = .{ .peer = "0badcafe", .seq = 2, .data = parsed.frame.req.data } });
    defer t.allocator.free(restamped);
    rig.core.handleMessage(2, restamped);
    try expectError(try tablet.collect(&rig, 2), .bad_session);
    try t.expectEqual(@as(usize, 0), rig.control.sent.items.len);

    rig.core.handleMessage(3, laptop_frame);
    try expectReply(try laptop.collect(&rig, 1), "{\"ok\":true}\n");
    try t.expectEqualStrings("ls\n", rig.control.sent.items);
}

test "a long reply is split into fragments that reassemble exactly" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    const big = try t.allocator.alloc(u8, 250 * 1024);
    defer t.allocator.free(big);
    for (big, 0..) |*b, i| b.* = 'a' + @as(u8, @intCast(i % 26));
    rig.control.big_text = big;

    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();
    const text = try laptop.seal("{\"cmd\":\"get-text\",\"id\":\"big\"}");
    defer t.allocator.free(text);
    rig.core.handleMessage(1, text);

    // 250 KiB plus the reply wrapper is three fragments of at most 96 KiB.
    try t.expectEqual(@as(usize, 3), rig.sink.count());
    for (rig.sink.frames.items) |frame| try t.expect(frame.len <= remote_frame.max_frame_bytes);

    const answer = try laptop.collect(&rig, 1);
    defer answer.deinit();
    try t.expect(answer == .reply);
    var reply = try protocol.parseResponse(t.allocator, answer.reply);
    defer reply.deinit();
    try t.expect(reply.ok);
    try t.expectEqualSlices(u8, big, reply.result_text.?);
}

test "a reply over the size limit is replaced by an error, and the session goes on" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    const huge = try t.allocator.alloc(u8, max_response_bytes + 1);
    defer t.allocator.free(huge);
    @memset(huge, 'x');
    rig.control.big_text = huge;

    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();
    const answer = try laptop.request(&rig, 1, "{\"cmd\":\"get-text\",\"id\":\"big\"}");
    defer answer.deinit();
    try t.expect(answer == .reply);
    var reply = try protocol.parseResponse(t.allocator, answer.reply);
    defer reply.deinit();
    try t.expect(!reply.ok);
    try t.expectEqualStrings(response_too_large, reply.error_msg);

    try expectReply(try laptop.request(&rig, 2, panes_line), panes_reply);
}

test "a reply that cannot be sent whole ends the session" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    const big = try t.allocator.alloc(u8, 250 * 1024);
    defer t.allocator.free(big);
    @memset(big, 'x');
    rig.control.big_text = big;

    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();
    try expectReply(try laptop.request(&rig, 1, panes_line), panes_reply);

    // The relay client's control lane takes two of the three fragments.
    rig.sink.accept_budget = 2;
    const text = try laptop.seal("{\"cmd\":\"get-text\",\"id\":\"big\"}");
    defer t.allocator.free(text);
    rig.core.handleMessage(2, text);
    try t.expectEqual(@as(usize, 2), rig.sink.count());
    try t.expectEqual(@as(usize, 0), rig.sessionCount());
    try t.expectEqual(@as(usize, 0), rig.controllerCount());

    rig.sink.clear();
    rig.sink.accept_budget = null;
    try expectError(try laptop.request(&rig, 3, panes_line), .bad_session);
}

test "a handshake whose answer cannot be sent leaves no session behind" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    rig.sink.accept_budget = 0;
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    try t.expect((try laptop.open(&rig, 0)) == .silence);
    try t.expectEqual(@as(usize, 0), rig.sessionCount());
}

test "a request that is not a valid command gets an error reply and the session goes on" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();

    try expectReply(try laptop.request(&rig, 1, "not json"), "{\"ok\":false,\"error\":\"invalid request\"}\n");
    try expectReply(try laptop.request(&rig, 2, "{\"cmd\":\"reboot\"}"), "{\"ok\":false,\"error\":\"invalid request\"}\n");
    try expectReply(
        try laptop.request(&rig, 3, "{\"cmd\":\"get-text\",\"id\":\"nope\"}"),
        "{\"ok\":false,\"error\":\"surface not found\"}\n",
    );
    try expectReply(try laptop.request(&rig, 4, panes_line), panes_reply);
}

test "a request that names a further device is refused, not run here" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();

    try expectReply(
        try laptop.request(&rig, 1, "{\"cmd\":\"send-text\",\"id\":\"s1\",\"data\":\"rm -rf /\\n\",\"remote\":\"ws-c\"}"),
        "{\"ok\":false,\"error\":\"remote device control cannot be chained\"}\n",
    );
    try t.expectEqual(@as(usize, 0), rig.control.sent.items.len);
    // Only the session line: the refused command never became a write here.
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, rig.audit.lines.items, "\n"));
}

test "the relay's notice that a controller left ends that controller's session only" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();
    var tablet: Controller = .{ .peer = "0badcafe", .key = tablet_key };
    (try tablet.open(&rig, 0)).deinit();
    try expectReply(try laptop.request(&rig, 1, panes_line), panes_reply);
    try expectReply(try tablet.request(&rig, 1, panes_line), panes_reply);
    try t.expectEqual(@as(usize, 2), rig.controllerCount());

    rig.core.handleMessage(2, "{\"type\":\"ctl-peer-closed\",\"peer\":\"a1b2c3d4\"}");
    try t.expectEqual(@as(usize, 1), rig.sessionCount());
    try expectError(try laptop.request(&rig, 3, panes_line), .bad_session);
    try expectReply(try tablet.request(&rig, 3, panes_line), panes_reply);

    // A notice about a peer nobody knows changes nothing.
    rig.core.handleMessage(4, "{\"type\":\"ctl-peer-closed\",\"peer\":\"ffffffff\"}");
    try t.expectEqual(@as(usize, 1), rig.sessionCount());
}

test "losing the relay connection ends every session" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();
    try expectReply(try laptop.request(&rig, 1, panes_line), panes_reply);

    rig.core.linkDown();
    try t.expectEqual(@as(usize, 0), rig.controllerCount());
    // The relay kept the controller's connection and its peer id; the old
    // session must not come back to life under it.
    try expectError(try laptop.request(&rig, 2, send_text_line), .bad_session);
    try t.expectEqual(@as(usize, 0), rig.control.sent.items.len);

    (try laptop.open(&rig, 3)).deinit();
    try expectReply(try laptop.request(&rig, 4, send_text_line), "{\"ok\":true}\n");
}

test "one controller too many is told the device is busy; reopening reuses the same slot" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var peer_ids: [max_sessions][8]u8 = undefined;
    var all: [max_sessions]Controller = undefined;
    for (&all, &peer_ids, 1..) |*controller, *peer, i| {
        controller.* = .{ .peer = try std.mem.print(peer, "{d:0>8}", .{i}), .key = laptop_key };
        (try controller.open(&rig, 0)).deinit();
    }
    try t.expectEqual(max_sessions, rig.sessionCount());

    var extra: Controller = .{ .peer = "0000beef", .key = laptop_key };
    const refused = try extra.open(&rig, 1);
    try t.expect(refused == .err);
    try t.expectEqual(remote_frame.ErrorCode.busy, refused.err);

    // One of them starts over: its old key stops working, nobody is
    // pushed out.
    const old_key = all[0].session_key;
    (try all[0].open(&rig, 2)).deinit();
    try t.expectEqual(max_sessions, rig.sessionCount());
    try t.expect(!std.mem.eql(u8, &old_key, &all[0].session_key));
    try expectReply(try all[0].request(&rig, 3, panes_line), panes_reply);
    try expectReply(try all[3].request(&rig, 3, panes_line), panes_reply);

    // A slot frees up when a controller leaves.
    rig.core.handleMessage(4, "{\"type\":\"ctl-peer-closed\",\"peer\":\"00000002\"}");
    (try extra.open(&rig, 5)).deinit();
    try expectReply(try extra.request(&rig, 6, panes_line), panes_reply);
}

test "a session with no request for thirty minutes is forgotten" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    try t.expect(rig.core.nextDeadlineMs() == null);

    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 1000)).deinit();
    try t.expectEqual(@as(?i64, 1000 + idle_timeout_ms), rig.core.nextDeadlineMs());

    // Each request pushes the deadline out.
    try expectReply(try laptop.request(&rig, 600_000, panes_line), panes_reply);
    try t.expectEqual(@as(?i64, 600_000 + idle_timeout_ms), rig.core.nextDeadlineMs());
    rig.core.expireIdle(600_000 + idle_timeout_ms - 1);
    try t.expectEqual(@as(usize, 1), rig.controllerCount());

    rig.core.expireIdle(600_000 + idle_timeout_ms);
    try t.expectEqual(@as(usize, 0), rig.controllerCount());
    try t.expect(rig.core.nextDeadlineMs() == null);
    try expectError(try laptop.request(&rig, 600_000 + idle_timeout_ms + 1, panes_line), .bad_session);
}

test "five failed handshakes silence every ctl-open for a minute" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var stranger: Controller = .{ .peer = "deadbeef", .key = testKey(200) };
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };

    for (0..open_failure_limit - 1) |_| try t.expect((try stranger.open(&rig, 0)) == .silence);
    // Not yet: a paired device still gets in, and stays in through what follows.
    (try laptop.open(&rig, 0)).deinit();
    try t.expect((try stranger.open(&rig, 100)) == .silence);

    const lookups = rig.peers.lookups;
    var tablet: Controller = .{ .peer = "0badcafe", .key = tablet_key };
    try t.expect((try tablet.open(&rig, 100 + open_lockout_ms - 1)) == .silence);
    // Ignored before the pairing file is even consulted.
    try t.expectEqual(lookups, rig.peers.lookups);
    try expectReply(try laptop.request(&rig, 200, panes_line), panes_reply);

    (try tablet.open(&rig, 100 + open_lockout_ms)).deinit();
    try expectReply(try tablet.request(&rig, 100 + open_lockout_ms + 1, panes_line), panes_reply);
}

test "a session whose first request does not open counts as a failed handshake" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    // Someone who saw the laptop's keyId on the relay but does not hold its key.
    var impostor: Controller = .{ .peer = "deadbeef", .key = laptop_key };

    for (0..open_failure_limit) |i| {
        const now: i64 = @intCast(i);
        (try impostor.open(&rig, now)).deinit();
        impostor.session_key = testKey(250);
        try expectError(try impostor.request(&rig, now, send_text_line), .bad_session);
    }
    try t.expect((try impostor.open(&rig, 10)) == .silence);
    try t.expectEqual(@as(usize, 0), rig.control.sent.items.len);
    try t.expectEqual(@as(usize, 0), rig.audit.lines.items.len);
}

test "a proven session clears the failure count; a later slip in it is not a failed handshake" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var stranger: Controller = .{ .peer = "deadbeef", .key = testKey(200) };
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };

    for (0..open_failure_limit - 1) |_| try t.expect((try stranger.open(&rig, 0)) == .silence);
    (try laptop.open(&rig, 0)).deinit();
    try expectReply(try laptop.request(&rig, 1, panes_line), panes_reply);
    try t.expectEqual(@as(u8, 0), rig.core.open_failures);

    // The paired device loses its place (a dropped frame, say) many times
    // over: that is not someone guessing keys.
    for (0..open_failure_limit + 1) |_| {
        const skipped = try laptop.sealAs(laptop.seq.last + 2, panes_line);
        defer t.allocator.free(skipped);
        rig.core.handleMessage(2, skipped);
        try expectError(try laptop.collect(&rig, laptop.seq.last + 2), .bad_session);
        (try laptop.open(&rig, 2)).deinit();
        try expectReply(try laptop.request(&rig, 2, panes_line), panes_reply);
    }
    try t.expect(rig.core.locked_until_ms == null);
}

test "the audit log gets one line per session and per write command, never for reads" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();
    // Nothing yet: an answered handshake proves nothing about the sender.
    try t.expectEqual(@as(usize, 0), rig.audit.lines.items.len);

    try expectReply(try laptop.request(&rig, 1, panes_line), panes_reply);
    try expectReply(try laptop.request(&rig, 2, send_text_line), "{\"ok\":true}\n");
    try expectReply(
        try laptop.request(&rig, 3, "{\"cmd\":\"send-keys\",\"id\":\"gone\",\"keys\":[\"enter\"]}"),
        "{\"ok\":false,\"error\":\"surface not found\"}\n",
    );
    (try laptop.request(&rig, 4, "{\"cmd\":\"spawn\",\"data\":\"ssh prod\"}")).deinit();
    (try laptop.request(&rig, 5, "{\"cmd\":\"get-text\",\"id\":\"s1\"}")).deinit();

    var tablet: Controller = .{ .peer = "0badcafe", .key = tablet_key };
    (try tablet.open(&rig, 6)).deinit();
    (try tablet.request(&rig, 7, send_text_line)).deinit();

    try t.expectEqualStrings(
        "{\"time\":\"1970-01-01T00:00:00Z\",\"device\":\"laptop-b\",\"event\":\"session\",\"access\":\"write\"}\n" ++
            "{\"time\":\"1970-01-01T00:00:00Z\",\"device\":\"laptop-b\",\"event\":\"send-text\",\"surface\":\"s1\",\"bytes\":3,\"result\":\"ok\"}\n" ++
            "{\"time\":\"1970-01-01T00:00:00Z\",\"device\":\"laptop-b\",\"event\":\"send-keys\",\"surface\":\"gone\",\"keys\":1,\"result\":\"error\"}\n" ++
            "{\"time\":\"1970-01-01T00:00:00Z\",\"device\":\"laptop-b\",\"event\":\"spawn\",\"bytes\":8,\"result\":\"ok\"}\n" ++
            "{\"time\":\"1970-01-01T00:00:00Z\",\"device\":\"tablet\",\"event\":\"session\",\"access\":\"read\"}\n" ++
            "{\"time\":\"1970-01-01T00:00:00Z\",\"device\":\"tablet\",\"event\":\"send-text\",\"surface\":\"s1\",\"bytes\":3,\"result\":\"denied\"}\n",
        rig.audit.lines.items,
    );
    try t.expect(std.mem.indexOf(u8, rig.audit.lines.items, "ssh prod") == null);
}

test "frames that are not a controller's are ignored" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();

    // Without the peer id the relay stamps: not from the relay.
    const unstamped = try remote_frame.encode(t.allocator, .{ .open = .{
        .key_id = remote_crypto.keyId(laptop_key),
        .nc = remote_crypto.randomHandshakeNonce(),
    } });
    defer t.allocator.free(unstamped);
    rig.core.handleMessage(1, unstamped);
    rig.core.handleMessage(1, "{\"type\":\"ctl-req\",\"seq\":1,\"data\":\"AAAA\"}");
    // What only a host sends, reflected back.
    rig.core.handleMessage(1, "{\"type\":\"ctl-error\",\"peer\":\"a1b2c3d4\",\"seq\":1,\"code\":\"bad-session\"}");
    rig.core.handleMessage(1, "{\"type\":\"ctl-res\",\"peer\":\"a1b2c3d4\",\"seq\":1,\"part\":0,\"last\":true,\"data\":\"AAAA\"}");
    // Malformed, unknown, or not ours.
    rig.core.handleMessage(1, "{\"type\":\"ctl-open\",\"peer\":\"a1b2c3d4\"}");
    rig.core.handleMessage(1, "{\"type\":\"ctl-future\",\"peer\":\"a1b2c3d4\"}");
    rig.core.handleMessage(1, "{\"type\":\"input-bytes\",\"surfaceId\":\"s1\",\"data\":\"6c73\"}");
    rig.core.handleMessage(1, "not json at all");

    try t.expectEqual(@as(usize, 0), rig.sink.count());
    try t.expectEqual(@as(usize, 1), rig.sessionCount());
    try t.expectEqual(@as(u8, 0), rig.core.open_failures);
    // The session is untouched by all of it.
    try expectReply(try laptop.request(&rig, 2, panes_line), panes_reply);
}

test "generation changes exactly when the set of controlling devices does" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };

    (try laptop.open(&rig, 0)).deinit();
    try t.expectEqual(@as(u64, 0), rig.core.generation);
    try expectReply(try laptop.request(&rig, 1, panes_line), panes_reply);
    try t.expectEqual(@as(u64, 1), rig.core.generation);
    try expectReply(try laptop.request(&rig, 2, panes_line), panes_reply);
    try t.expectEqual(@as(u64, 1), rig.core.generation);

    // Hanging up is not leaving yet.
    rig.core.handleMessage(3, "{\"type\":\"ctl-peer-closed\",\"peer\":\"a1b2c3d4\"}");
    try t.expectEqual(@as(u64, 1), rig.core.generation);
    rig.core.linkDown();
    try t.expectEqual(@as(u64, 2), rig.core.generation);
    rig.core.linkDown();
    try t.expectEqual(@as(u64, 2), rig.core.generation);
}

test "a device that connects for each command is in control throughout, and logged once" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var out: [max_sessions]ControllerInfo = undefined;
    const peer_ids = [_][]const u8{ "00000001", "00000002", "00000003" };
    const closed = "{\"type\":\"ctl-peer-closed\",\"peer\":\"0000000";
    var now: i64 = 0;
    for (peer_ids, 1..) |peer, i| {
        var laptop: Controller = .{ .peer = peer, .key = laptop_key };
        (try laptop.open(&rig, now)).deinit();
        try expectReply(try laptop.request(&rig, now, panes_line), panes_reply);
        try t.expectEqual(@as(usize, 1), rig.core.controllers(&out));
        var buf: [80]u8 = undefined;
        rig.core.handleMessage(now, try std.mem.print(&buf, "{s}{d}\"}}", .{ closed, i }));
        try t.expectEqual(@as(usize, 0), rig.sessionCount());
        try t.expectEqual(@as(usize, 1), rig.core.controllers(&out));
        try t.expectEqualStrings("laptop-b", out[0].name());
        now += linger_ms - 1;
        rig.core.expireIdle(now);
    }
    try t.expectEqual(@as(u64, 1), rig.core.generation);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, rig.audit.lines.items, "\n"));

    // Then it stays away.
    try t.expectEqual(@as(?i64, now + 1), rig.core.nextDeadlineMs());
    rig.core.expireIdle(now + 1);
    try t.expectEqual(@as(usize, 0), rig.controllerCount());
    try t.expectEqual(@as(u64, 2), rig.core.generation);
    try t.expect(rig.core.nextDeadlineMs() == null);
}

test "two sessions of one device are one device in control; one that never proved itself does not linger" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var first: Controller = .{ .peer = "00000001", .key = laptop_key };
    var second: Controller = .{ .peer = "00000002", .key = laptop_key };
    var tablet: Controller = .{ .peer = "0badcafe", .key = tablet_key };
    (try first.open(&rig, 0)).deinit();
    (try second.open(&rig, 0)).deinit();
    (try tablet.open(&rig, 0)).deinit();
    try expectReply(try first.request(&rig, 1, panes_line), panes_reply);
    try expectReply(try second.request(&rig, 1, panes_line), panes_reply);
    try t.expectEqual(@as(usize, 1), rig.controllerCount());

    rig.core.handleMessage(2, "{\"type\":\"ctl-peer-closed\",\"peer\":\"0badcafe\"}");
    rig.core.handleMessage(2, "{\"type\":\"ctl-peer-closed\",\"peer\":\"00000001\"}");
    try t.expectEqual(@as(usize, 1), rig.controllerCount());
    try t.expectEqual(@as(u64, 1), rig.core.generation);

    // Unpaired while it lingers: gone at once.
    rig.core.handleMessage(3, "{\"type\":\"ctl-peer-closed\",\"peer\":\"00000002\"}");
    try t.expect(rig.core.inUse());
    rig.peers.grants = &.{};
    rig.core.recheckPairings();
    try t.expect(!rig.core.inUse());
    try t.expectEqual(@as(usize, 0), rig.controllerCount());
}

test "a pairing file that was written again is noticed" {
    const platform_dirs = @import("../platform/dirs.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(app_io.io(), ".", t.allocator);
    defer t.allocator.free(dir_path);
    platform_dirs.setTestConfigDirForCurrentThread(dir_path);
    defer platform_dirs.clearTestConfigDirForCurrentThread();

    var peers = peers_mod.Peers.init(t.allocator);
    defer peers.deinit();
    const none: PairingStamp = .read(t.allocator);
    try peers.putAccept(.{ .name = "laptop-b", .key = laptop_key, .access = .read });
    try peers_mod.write(t.allocator, &peers);
    const first: PairingStamp = .read(t.allocator);
    try t.expect(!std.meta.eql(none, first));
    try t.expect(std.meta.eql(first, PairingStamp.read(t.allocator)));
    try t.expect(peers.removeAccept("laptop-b"));
    try peers_mod.write(t.allocator, &peers);
    try t.expect(!std.meta.eql(first, PairingStamp.read(t.allocator)));
}

test "lowering the mode under a live session changes what is reported, and says so" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    var out: [max_sessions]ControllerInfo = undefined;

    // No session yet: nothing reported, so nothing changed.
    rig.core.setMode(.read);
    rig.core.setMode(.write);
    try t.expectEqual(@as(u64, 0), rig.core.generation);

    (try laptop.open(&rig, 0)).deinit();
    try expectReply(try laptop.request(&rig, 1, panes_line), panes_reply);
    try t.expectEqual(@as(usize, 1), rig.core.controllers(&out));
    try t.expectEqual(protocol.Access.write, out[0].access);
    const before = rig.core.generation;

    rig.core.setMode(.write);
    try t.expectEqual(before, rig.core.generation);
    rig.core.setMode(.read);
    try t.expectEqual(before + 1, rig.core.generation);
    try t.expectEqual(@as(usize, 1), rig.core.controllers(&out));
    try t.expectEqual(protocol.Access.read, out[0].access);
}

// ---- held requests ----

const wait_idle_line = "{\"cmd\":\"agent-state\",\"id\":\"s1\",\"waitMs\":1000,\"until\":[\"idle\",\"done\"]}";
const wait_text_line = "{\"cmd\":\"get-text\",\"id\":\"s1\",\"waitMs\":1000,\"pattern\":\"BUILD OK\"}";
const idle_matched = "{\"ok\":true,\"result\":" ++ idle_json ++ ",\"matched\":true}\n";
const running_unmatched = "{\"ok\":true,\"result\":" ++ running_json ++ ",\"matched\":false}\n";

test "a wait for what is already there is answered at once" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();

    try expectReply(try laptop.request(&rig, 1, wait_idle_line), idle_matched);
    try t.expectEqual(@as(usize, 0), rig.core.heldCount());

    rig.control.text = "cc main.c\nBUILD OK\n";
    try expectReply(try laptop.request(&rig, 2, wait_text_line), "{\"ok\":true,\"result\":\"cc main.c\\nBUILD OK\\n\",\"matched\":true}\n");
    try t.expectEqual(@as(usize, 0), rig.core.heldCount());
}

test "a held wait is answered once, at the look that finds what it waits for" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();

    rig.control.agent = running_json;
    const answer = try laptop.request(&rig, 1000, wait_idle_line);
    try t.expect(answer == .silence);
    try t.expectEqual(@as(usize, 1), rig.core.heldCount());

    // Still running at the next looks: nothing is sent.
    rig.core.pollWaits(1100);
    rig.core.pollWaits(1200);
    try t.expectEqual(@as(usize, 0), rig.sink.count());

    rig.control.agent = idle_json;
    rig.core.pollWaits(1300);
    try expectReply(try laptop.collect(&rig, 1), idle_matched);
    try t.expectEqual(@as(usize, 0), rig.core.heldCount());

    // Answered: no second answer, however long the look goes on.
    rig.core.pollWaits(1400);
    rig.core.pollWaits(9000);
    try t.expectEqual(@as(usize, 0), rig.sink.count());
}

test "a held text wait is answered with the text that matched" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();

    rig.control.text = "cc main.c\n";
    try t.expect(try laptop.request(&rig, 0, wait_text_line) == .silence);
    rig.core.pollWaits(100);
    try t.expectEqual(@as(usize, 0), rig.sink.count());

    rig.control.text = "cc main.c\nBUILD OK\n$ ";
    rig.core.pollWaits(200);
    try expectReply(try laptop.collect(&rig, 1), "{\"ok\":true,\"result\":\"cc main.c\\nBUILD OK\\n$ \",\"matched\":true}\n");
}

test "a wait whose time runs out is answered with what there is, unmatched" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();

    rig.control.agent = running_json;
    try t.expect(try laptop.request(&rig, 5000, wait_idle_line) == .silence);
    var now: i64 = 5100;
    while (now < 6000) : (now += 100) rig.core.pollWaits(now);
    try t.expectEqual(@as(usize, 0), rig.sink.count());
    try t.expectEqual(@as(usize, 1), rig.core.heldCount());

    rig.core.pollWaits(6000);
    try expectReply(try laptop.collect(&rig, 1), running_unmatched);
    try t.expectEqual(@as(usize, 0), rig.core.heldCount());

    // The same for text: what is on the screen when the time is up.
    rig.control.text = "cc main.c\n";
    try t.expect(try laptop.request(&rig, 7000, wait_text_line) == .silence);
    rig.control.text = "cc main.c\ncc util.c\n";
    rig.core.pollWaits(7900);
    try t.expectEqual(@as(usize, 0), rig.sink.count());
    rig.core.pollWaits(8000);
    try expectReply(try laptop.collect(&rig, 2), "{\"ok\":true,\"result\":\"cc main.c\\ncc util.c\\n\",\"matched\":false}\n");
}

test "what comes true at the last look still counts as matched" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();

    rig.control.agent = running_json;
    try t.expect(try laptop.request(&rig, 0, wait_idle_line) == .silence);
    rig.control.agent = idle_json;
    rig.core.pollWaits(1000);
    try expectReply(try laptop.collect(&rig, 1), idle_matched);
}

test "no request is held longer than 25 seconds, whatever it asks for" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();

    rig.control.agent = running_json;
    const line = "{\"cmd\":\"agent-state\",\"id\":\"s1\",\"waitMs\":3600000,\"until\":[\"idle\"]}";
    try t.expect(try laptop.request(&rig, 0, line) == .silence);
    rig.core.pollWaits(24_900);
    try t.expectEqual(@as(usize, 0), rig.sink.count());
    rig.core.pollWaits(25_000);
    try expectReply(try laptop.collect(&rig, 1), running_unmatched);
}

test "held requests are looked at every 100 ms, not at every turn of the worker" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();

    // Nothing held: nothing to look at, and nothing to wake up for but the
    // idle timeout.
    rig.core.pollWaits(50);
    try t.expectEqual(@as(u32, 0), rig.control.reads);
    try t.expectEqual(@as(?i64, idle_timeout_ms), rig.core.nextDeadlineMs());

    rig.control.agent = running_json;
    try t.expect(try laptop.request(&rig, 1000, wait_idle_line) == .silence);
    const after_hold = rig.control.reads; // the look made on arrival
    try t.expectEqual(@as(u32, 1), after_hold);
    try t.expectEqual(@as(?i64, 1100), rig.core.nextDeadlineMs());

    rig.core.pollWaits(1000);
    rig.core.pollWaits(1050);
    rig.core.pollWaits(1099);
    try t.expectEqual(after_hold, rig.control.reads);
    rig.core.pollWaits(1100);
    try t.expectEqual(after_hold + 1, rig.control.reads);
    try t.expectEqual(@as(?i64, 1200), rig.core.nextDeadlineMs());
    rig.core.pollWaits(1150);
    try t.expectEqual(after_hold + 1, rig.control.reads);
    // A late look sets the next one from when it happened.
    rig.core.pollWaits(1230);
    try t.expectEqual(after_hold + 2, rig.control.reads);
    try t.expectEqual(@as(?i64, 1330), rig.core.nextDeadlineMs());

    // A second wait joins the rhythm instead of resetting it.
    try t.expect(try laptop.request(&rig, 1300, wait_idle_line) == .silence);
    try t.expectEqual(@as(?i64, 1330), rig.core.nextDeadlineMs());

    // Answered: back to the idle timeout alone.
    rig.control.agent = idle_json;
    rig.core.pollWaits(1330);
    try expectReply(try laptop.collect(&rig, 1), idle_matched);
    try expectReply(try laptop.collect(&rig, 2), idle_matched);
    try t.expectEqual(@as(?i64, 1300 + idle_timeout_ms), rig.core.nextDeadlineMs());
}

test "other requests of the session are served while one is held, each answer under its own number" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();

    rig.control.agent = running_json;
    try t.expect(try laptop.request(&rig, 0, wait_idle_line) == .silence);
    try expectReply(try laptop.request(&rig, 10, panes_line), panes_reply);
    try expectReply(try laptop.request(&rig, 20, send_text_line), "{\"ok\":true}\n");
    try t.expectEqualStrings("ls\n", rig.control.sent.items);
    try t.expectEqual(@as(usize, 1), rig.core.heldCount());

    rig.control.agent = idle_json;
    rig.core.pollWaits(100);
    try expectReply(try laptop.collect(&rig, 1), idle_matched);
}

test "a surface closed under a wait ends it with the answer a plain request gets" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();

    rig.control.agent = running_json;
    try t.expect(try laptop.request(&rig, 0, wait_idle_line) == .silence);
    rig.control.text = "cc main.c\n";
    try t.expect(try laptop.request(&rig, 0, wait_text_line) == .silence);

    rig.control.gone = true;
    rig.core.pollWaits(100);
    try expectReply(try laptop.collect(&rig, 1), "{\"ok\":false,\"error\":\"surface not found\"}\n");
    try expectReply(try laptop.collect(&rig, 2), "{\"ok\":false,\"error\":\"surface not found\"}\n");
    try t.expectEqual(@as(usize, 0), rig.core.heldCount());

    // And one that was never there is not held at all.
    try expectReply(try laptop.request(&rig, 200, wait_idle_line), "{\"ok\":false,\"error\":\"surface not found\"}\n");
    try t.expectEqual(@as(usize, 0), rig.core.heldCount());
}

test "a wait this device cannot check is answered at once, without a verdict" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();

    rig.control.agent = running_json;
    const plain_running = "{\"ok\":true,\"result\":" ++ running_json ++ "}\n";
    // A state from a newer build, an agent from a newer build, a pattern
    // that is not a regex, and a wait with nothing to wait for.
    for ([_][]const u8{
        "{\"cmd\":\"agent-state\",\"id\":\"s1\",\"waitMs\":1000,\"until\":[\"idle\",\"pondering\"]}",
        "{\"cmd\":\"agent-state\",\"id\":\"s1\",\"waitMs\":1000,\"until\":[\"idle\"],\"app\":\"hal9000\"}",
        "{\"cmd\":\"agent-state\",\"id\":\"s1\",\"waitMs\":1000}",
    }) |line| {
        try expectReply(try laptop.request(&rig, 0, line), plain_running);
    }
    for ([_][]const u8{
        "{\"cmd\":\"get-text\",\"id\":\"s1\",\"waitMs\":1000,\"pattern\":\"(unclosed\",\"regex\":true}",
        "{\"cmd\":\"get-text\",\"id\":\"s1\",\"waitMs\":1000}",
    }) |line| {
        try expectReply(try laptop.request(&rig, 0, line), "{\"ok\":true,\"result\":\"screen\"}\n");
    }
    try t.expectEqual(@as(usize, 0), rig.core.heldCount());
}

test "a command that types is never held, whatever wait it carries" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();

    rig.control.agent = running_json;
    const line = "{\"cmd\":\"send-text\",\"id\":\"s1\",\"data\":\"ls\\n\",\"waitMs\":1000,\"until\":[\"idle\"],\"pattern\":\"zzz\"}";
    try expectReply(try laptop.request(&rig, 0, line), "{\"ok\":true}\n");
    try t.expectEqualStrings("ls\n", rig.control.sent.items);
    try t.expectEqual(@as(usize, 0), rig.core.heldCount());
    rig.core.pollWaits(100);
    try t.expectEqualStrings("ls\n", rig.control.sent.items);
}

test "a read-only controller can wait: waiting changes nothing" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var tablet: Controller = .{ .peer = "0badcafe", .key = tablet_key };
    (try tablet.open(&rig, 0)).deinit();

    rig.control.agent = running_json;
    try t.expect(try tablet.request(&rig, 0, wait_idle_line) == .silence);
    rig.control.agent = idle_json;
    rig.core.pollWaits(100);
    try expectReply(try tablet.collect(&rig, 1), idle_matched);
    try t.expectEqualStrings("{\"time\":\"1970-01-01T00:00:00Z\",\"device\":\"tablet\",\"event\":\"session\",\"access\":\"read\"}\n", rig.audit.lines.items);
}

test "a session that ends takes its held requests with it, unanswered" {
    const Ending = enum { peer_closed, link_down, mode_off, unpaired, idle, reopened, bad_frame };
    for ([_]Ending{ .peer_closed, .link_down, .mode_off, .unpaired, .idle, .reopened, .bad_frame }) |ending| {
        var rig: Rig = .{};
        rig.start(.write);
        defer rig.deinit();
        var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
        var tablet: Controller = .{ .peer = "0badcafe", .key = tablet_key };
        (try laptop.open(&rig, 0)).deinit();
        (try tablet.open(&rig, 0)).deinit();

        rig.control.agent = running_json;
        try t.expect(try laptop.request(&rig, 0, wait_idle_line) == .silence);
        try t.expect(try laptop.request(&rig, 0, wait_idle_line) == .silence);
        try t.expect(try tablet.request(&rig, 0, wait_idle_line) == .silence);
        try t.expectEqual(@as(usize, 3), rig.core.heldCount());

        // What the tablet holds stays, unless everything goes.
        var left: usize = 1;
        switch (ending) {
            .peer_closed => rig.core.handleMessage(10, "{\"type\":\"ctl-peer-closed\",\"peer\":\"a1b2c3d4\"}"),
            .link_down => {
                rig.core.linkDown();
                left = 0;
            },
            .mode_off => {
                rig.core.setMode(.off);
                left = 0;
            },
            .unpaired => {
                rig.peers.grants = default_grants[1..];
                rig.core.recheckPairings();
            },
            .idle => {
                rig.core.expireIdle(idle_timeout_ms);
                left = 0;
            },
            .reopened => (try laptop.open(&rig, 10)).deinit(),
            .bad_frame => {
                // A number out of sequence: the session is over.
                const text = try laptop.sealAs(9, panes_line);
                defer t.allocator.free(text);
                rig.core.handleMessage(10, text);
            },
        }
        try t.expectEqual(left, rig.core.heldCount());
        rig.sink.clear();

        // Nothing is sent for the requests that went, now or later.
        rig.control.agent = idle_json;
        rig.core.pollWaits(idle_timeout_ms + 100);
        if (left == 1) try expectReply(try tablet.collect(&rig, 1), idle_matched);
        try t.expectEqual(@as(usize, 0), rig.sink.count());
        try t.expectEqual(@as(usize, 0), rig.core.heldCount());
    }
}

test "one controller holds as many requests as it may; one more is answered at once, and others still hold theirs" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    var tablet: Controller = .{ .peer = "0badcafe", .key = tablet_key };
    (try laptop.open(&rig, 0)).deinit();
    (try tablet.open(&rig, 0)).deinit();

    rig.control.agent = running_json;
    for (0..max_waits_per_session) |_| {
        try t.expect(try laptop.request(&rig, 0, wait_idle_line) == .silence);
    }
    try t.expectEqual(max_waits_per_session, rig.core.heldCount());
    try expectReply(try laptop.request(&rig, 0, wait_idle_line), running_unmatched);
    try t.expectEqual(max_waits_per_session, rig.core.heldCount());

    try t.expect(try tablet.request(&rig, 0, wait_idle_line) == .silence);
    try t.expectEqual(max_waits_per_session + 1, rig.core.heldCount());

    // One answered makes room for one more.
    rig.control.agent = idle_json;
    rig.core.pollWaits(100);
    for (1..max_waits_per_session + 1) |seq| try expectReply(try laptop.collect(&rig, seq), idle_matched);
    try expectReply(try tablet.collect(&rig, 1), idle_matched);
    rig.control.agent = running_json;
    try t.expect(try laptop.request(&rig, 200, wait_idle_line) == .silence);
}

test "an answer that cannot be sent ends the session, and its other held requests with it" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    var tablet: Controller = .{ .peer = "0badcafe", .key = tablet_key };
    (try laptop.open(&rig, 0)).deinit();
    (try tablet.open(&rig, 0)).deinit();

    rig.control.agent = running_json;
    rig.control.text = "cc main.c\n";
    for (0..3) |_| try t.expect(try laptop.request(&rig, 0, wait_idle_line) == .silence);
    try t.expect(try tablet.request(&rig, 0, wait_text_line) == .silence);
    try t.expectEqual(@as(usize, 4), rig.core.heldCount());

    // The laptop's waits come true, and the relay takes nothing: its first
    // answer cannot be sent, so the session ends and the other two go with
    // it rather than being tried one by one.
    rig.control.agent = idle_json;
    rig.sink.accept_budget = 0;
    rig.core.pollWaits(100);
    try t.expectEqual(@as(usize, 1), rig.sessionCount());
    try t.expectEqual(@as(usize, 1), rig.core.heldCount());

    // The tablet's wait is untouched and is answered when its turn comes.
    rig.sink.accept_budget = null;
    rig.control.text = "cc main.c\nBUILD OK\n";
    rig.core.pollWaits(200);
    try expectReply(try tablet.collect(&rig, 1), "{\"ok\":true,\"result\":\"cc main.c\\nBUILD OK\\n\",\"matched\":true}\n");
    try t.expectEqual(@as(usize, 0), rig.core.heldCount());
}

test "held requests are freed with the core" {
    var rig: Rig = .{};
    rig.start(.write);
    defer rig.deinit();
    var laptop: Controller = .{ .peer = "a1b2c3d4", .key = laptop_key };
    (try laptop.open(&rig, 0)).deinit();
    rig.control.agent = running_json;
    rig.control.text = "cc main.c\n";
    try t.expect(try laptop.request(&rig, 0, wait_idle_line) == .silence);
    try t.expect(try laptop.request(&rig, 0, wait_text_line) == .silence);
    // `rig.deinit` runs under the testing allocator: a leak fails the test.
}

// ---- threaded host ----

const HostRig = struct {
    hub: remote_hub.Hub,
    control: FakeControl = .{},
    relay: FakeSink = .{},
    peers: FakePeers = .{ .grants = &default_grants },
    audit: FakeAudit = .{},
    changes: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    host: *Host = undefined,

    fn start(self: *HostRig, mode: Mode) !void {
        self.hub.addCtlTransport(&self.relay, streamSend, FakeSink.send);
        self.host = try Host.create(t.allocator, &self.hub, self.control.iface(), .{
            .device_name = "ws-a",
            .mode = mode,
            .on_change = .{ .ctx = self, .notify_fn = onChange },
            .lookup = .{ .ctx = &self.peers, .find_fn = FakePeers.find },
            .audit = .{ .ctx = &self.audit, .record_fn = FakeAudit.record },
        });
    }

    fn deinit(self: *HostRig) void {
        self.host.destroy();
        self.hub.removeTransport(&self.relay);
        self.hub.deinit();
        self.control.deinit();
        self.relay.deinit();
        self.audit.deinit();
    }

    fn streamSend(_: *anyopaque, _: []const u8) void {}

    fn onChange(ctx: ?*anyopaque) void {
        const self: *HostRig = @ptrCast(@alignCast(ctx.?));
        _ = self.changes.fetchAdd(1, .monotonic);
    }

    /// Wait for the worker to hand the relay a frame. Caller frees.
    fn awaitFrame(self: *HostRig) ![]u8 {
        for (0..2000) |_| {
            if (self.relay.take()) |frame| return frame;
            app_io.sleep(std.time.ns_per_ms);
        }
        return error.TestTimedOut;
    }

    fn awaitControllers(self: *HostRig, expected: usize) !void {
        var out: [max_sessions]ControllerInfo = undefined;
        for (0..2000) |_| {
            if (self.host.controllers(&out) == expected) return;
            app_io.sleep(std.time.ns_per_ms);
        }
        return error.TestTimedOut;
    }
};

test "Host serves a session through the hub on its own thread" {
    var rig: HostRig = .{ .hub = remote_hub.Hub.init(t.allocator) };
    try rig.start(.write);
    defer rig.deinit();

    // Handshake, as the relay client's receive thread would deliver it.
    const key = laptop_key;
    const nc = remote_crypto.randomHandshakeNonce();
    const open_text = try remote_frame.encode(t.allocator, .{ .open = .{
        .peer = "a1b2c3d4",
        .key_id = remote_crypto.keyId(key),
        .nc = nc,
    } });
    defer t.allocator.free(open_text);
    try t.expect(rig.hub.routeCtlMessage(open_text));

    const ack_text = try rig.awaitFrame();
    defer t.allocator.free(ack_text);
    var ack = try remote_frame.parse(t.allocator, ack_text);
    defer ack.deinit();
    const session_key = remote_crypto.deriveSessionKey(key, nc, ack.frame.open_ack.nh);

    // One write request.
    const sealed = try remote_crypto.seal(t.allocator, session_key, remote_crypto.Aad.request(1).slice(), send_text_line);
    defer t.allocator.free(sealed);
    const req_text = try remote_frame.encode(t.allocator, .{ .req = .{ .peer = "a1b2c3d4", .seq = 1, .data = sealed } });
    defer t.allocator.free(req_text);
    try t.expect(rig.hub.routeCtlMessage(req_text));

    const res_text = try rig.awaitFrame();
    defer t.allocator.free(res_text);
    var res = try remote_frame.parse(t.allocator, res_text);
    defer res.deinit();
    const reply = try remote_crypto.open(t.allocator, session_key, remote_crypto.Aad.response(1, 0).slice(), res.frame.res.data);
    defer t.allocator.free(reply);
    try t.expectEqualStrings("{\"ok\":true}\n", reply);
    try t.expectEqualStrings("ls\n", rig.control.sent.items);

    // The controlling device is published for the UI, with a change notice.
    try rig.awaitControllers(1);
    var out: [max_sessions]ControllerInfo = undefined;
    try t.expectEqual(@as(usize, 1), rig.host.controllers(&out));
    try t.expectEqualStrings("laptop-b", out[0].name());
    try t.expect(rig.changes.load(.monotonic) >= 1);

    // A pairing check with the device still paired changes nothing.
    rig.host.pairingsChanged();
    app_io.sleep(20 * std.time.ns_per_ms);
    try t.expectEqual(@as(usize, 1), rig.host.controllers(&out));

    // The relay connection drops: the session is gone, and says so.
    rig.hub.ctlLinkDown();
    try rig.awaitControllers(0);
    const sealed2 = try remote_crypto.seal(t.allocator, session_key, remote_crypto.Aad.request(2).slice(), send_text_line);
    defer t.allocator.free(sealed2);
    const req2_text = try remote_frame.encode(t.allocator, .{ .req = .{ .peer = "a1b2c3d4", .seq = 2, .data = sealed2 } });
    defer t.allocator.free(req2_text);
    try t.expect(rig.hub.routeCtlMessage(req2_text));
    const err_text = try rig.awaitFrame();
    defer t.allocator.free(err_text);
    var err_frame = try remote_frame.parse(t.allocator, err_text);
    defer err_frame.deinit();
    try t.expectEqual(remote_frame.ErrorCode.bad_session, err_frame.frame.err.code);
    try t.expectEqualStrings("ls\n", rig.control.sent.items);
}

test "Host.pairingsChanged ends the session of a device that was unpaired, and says so to the UI" {
    var rig: HostRig = .{ .hub = remote_hub.Hub.init(t.allocator) };
    try rig.start(.write);
    defer rig.deinit();

    const nc = remote_crypto.randomHandshakeNonce();
    const open_text = try remote_frame.encode(t.allocator, .{ .open = .{
        .peer = "a1b2c3d4",
        .key_id = remote_crypto.keyId(laptop_key),
        .nc = nc,
    } });
    defer t.allocator.free(open_text);
    try t.expect(rig.hub.routeCtlMessage(open_text));
    const ack_text = try rig.awaitFrame();
    defer t.allocator.free(ack_text);
    var ack = try remote_frame.parse(t.allocator, ack_text);
    defer ack.deinit();
    const session_key = remote_crypto.deriveSessionKey(laptop_key, nc, ack.frame.open_ack.nh);

    const sealed = try remote_crypto.seal(t.allocator, session_key, remote_crypto.Aad.request(1).slice(), panes_line);
    defer t.allocator.free(sealed);
    const req_text = try remote_frame.encode(t.allocator, .{ .req = .{ .peer = "a1b2c3d4", .seq = 1, .data = sealed } });
    defer t.allocator.free(req_text);
    try t.expect(rig.hub.routeCtlMessage(req_text));
    t.allocator.free(try rig.awaitFrame());
    try rig.awaitControllers(1);
    const changes = rig.changes.load(.monotonic);

    // The worker is idle: it reads the pairings only when asked to.
    rig.peers.grants = default_grants[1..];
    const counted = rig.host.changeCount();
    rig.host.pairingsChanged();
    try rig.awaitControllers(0);
    // The count and the hook follow the snapshot by a moment.
    for (0..2000) |_| {
        if (rig.host.changeCount() > counted and rig.changes.load(.monotonic) > changes) break;
        app_io.sleep(std.time.ns_per_ms);
    } else return error.TestTimedOut;
    try t.expectEqualStrings("ws-a", rig.host.deviceName());
    try t.expectEqual(Mode.write, rig.host.currentMode());
    rig.host.setMode(.read);
    try t.expectEqual(Mode.read, rig.host.currentMode());
}

test "Host.setMode reaches the worker: off silences it, on serves again" {
    var rig: HostRig = .{ .hub = remote_hub.Hub.init(t.allocator) };
    try rig.start(.off);
    defer rig.deinit();

    const nc = remote_crypto.randomHandshakeNonce();
    const open_text = try remote_frame.encode(t.allocator, .{ .open = .{
        .peer = "a1b2c3d4",
        .key_id = remote_crypto.keyId(laptop_key),
        .nc = nc,
    } });
    defer t.allocator.free(open_text);

    // Off: the frame is consumed by the hub and nothing comes back.
    try t.expect(rig.hub.routeCtlMessage(open_text));
    app_io.sleep(30 * std.time.ns_per_ms);
    try t.expectEqual(@as(usize, 0), rig.relay.count());

    rig.host.setMode(.read);
    // The mode change and the frame race to the worker; retry until served.
    var served = false;
    for (0..200) |_| {
        try t.expect(rig.hub.routeCtlMessage(open_text));
        app_io.sleep(5 * std.time.ns_per_ms);
        if (rig.relay.take()) |frame| {
            defer t.allocator.free(frame);
            var ack = try remote_frame.parse(t.allocator, frame);
            defer ack.deinit();
            const session_key = remote_crypto.deriveSessionKey(laptop_key, nc, ack.frame.open_ack.nh);
            const grant = try remote_crypto.open(t.allocator, session_key, remote_crypto.Aad.ack().slice(), ack.frame.open_ack.data);
            defer t.allocator.free(grant);
            // With the name of this run, the same for as long as it lasts.
            const expected = try t.allocator.print("{{\"device\":\"ws-a\",\"access\":\"read\",\"instance\":\"{s}\"}}", .{&activity.shared.instance()});
            defer t.allocator.free(expected);
            try t.expectEqualStrings(expected, grant);
            served = true;
            break;
        }
    }
    try t.expect(served);
}

test "Host drops frames that arrive after it unregistered, and stops cleanly with work pending" {
    var rig: HostRig = .{ .hub = remote_hub.Hub.init(t.allocator) };
    try rig.start(.write);

    // Flood the inbox past its limit; the hub must never block on it.
    for (0..max_inbox * 2) |_| {
        try t.expect(rig.hub.routeCtlMessage("{\"type\":\"ctl-peer-closed\",\"peer\":\"ffffffff\"}"));
    }
    rig.deinit();
}

test "Host answers a held request when what it waits for happens, with no frame to wake it" {
    var rig: HostRig = .{ .hub = remote_hub.Hub.init(t.allocator) };
    rig.control.busy.store(true, .release);
    try rig.start(.write);
    defer rig.deinit();

    const nc = remote_crypto.randomHandshakeNonce();
    const open_text = try remote_frame.encode(t.allocator, .{ .open = .{
        .peer = "a1b2c3d4",
        .key_id = remote_crypto.keyId(laptop_key),
        .nc = nc,
    } });
    defer t.allocator.free(open_text);
    try t.expect(rig.hub.routeCtlMessage(open_text));
    const ack_text = try rig.awaitFrame();
    defer t.allocator.free(ack_text);
    var ack = try remote_frame.parse(t.allocator, ack_text);
    defer ack.deinit();
    const session_key = remote_crypto.deriveSessionKey(laptop_key, nc, ack.frame.open_ack.nh);

    const line = "{\"cmd\":\"agent-state\",\"id\":\"s1\",\"waitMs\":20000,\"until\":[\"idle\"]}";
    const sealed = try remote_crypto.seal(t.allocator, session_key, remote_crypto.Aad.request(1).slice(), line);
    defer t.allocator.free(sealed);
    const req_text = try remote_frame.encode(t.allocator, .{ .req = .{ .peer = "a1b2c3d4", .seq = 1, .data = sealed } });
    defer t.allocator.free(req_text);
    try t.expect(rig.hub.routeCtlMessage(req_text));

    // Held: several looks go by and nothing is sent.
    app_io.sleep(350 * std.time.ns_per_ms);
    try t.expectEqual(@as(usize, 0), rig.relay.count());

    // The agent finishes. Nothing arrives from the relay to wake the worker;
    // it finds out at its next look.
    rig.control.busy.store(false, .release);
    const res_text = try rig.awaitFrame();
    defer t.allocator.free(res_text);
    var res = try remote_frame.parse(t.allocator, res_text);
    defer res.deinit();
    try t.expectEqual(@as(u64, 1), res.frame.res.seq);
    const reply = try remote_crypto.open(t.allocator, session_key, remote_crypto.Aad.response(1, 0).slice(), res.frame.res.data);
    defer t.allocator.free(reply);
    try t.expectEqualStrings(idle_matched, reply);
}
