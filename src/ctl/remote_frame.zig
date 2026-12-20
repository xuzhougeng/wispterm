//! Relay envelopes of ctl-over-relay: the JSON messages a controller and a
//! host exchange through the relay. The relay reads only `type` and `peer`
//! and routes on them; `data` is sealed by remote_crypto.zig.
//! Spec: docs/protocols/device-control.md
//!
//!     ctl-open         controller → host   start a session (keyId, nc)
//!     ctl-open-ack     host → controller   nh + sealed grant
//!     ctl-req          controller → host   one sealed request
//!     ctl-res          host → controller   one sealed response fragment
//!     ctl-error        host → controller   the session is unusable
//!     ctl-peer-closed  relay → host        a controller went away
//!
//! Pure: std only, plus the constants of remote_crypto.zig.
const std = @import("std");
const remote_crypto = @import("remote_crypto.zig");

pub const PROTOCOL_VERSION: u32 = 1;

/// The relay drops anything larger than this (one WebSocket text message).
pub const max_frame_bytes: usize = 256 * 1024;

/// Plaintext carried by one `ctl-res`. A longer response is split.
pub const max_fragment_plain: usize = 96 * 1024;

/// The relay assigns 8 hex characters; anything of this shape is accepted so
/// the relay can change its ids without a protocol bump.
pub const max_peer_len: usize = 32;

/// What the relay adds to a controller's frame: `,"peer":"<id>"`. `encode`
/// keeps this much free in a frame without a peer id, so the stamped frame the
/// host receives is still within `max_frame_bytes`.
const peer_stamp_room: usize = ",\"peer\":\"\"".len + max_peer_len;

comptime {
    // A full fragment, sealed and base64-encoded, must fit a frame with room
    // for the envelope around it.
    const sealed = max_fragment_plain + remote_crypto.overhead;
    const encoded = (sealed + 2) / 3 * 4;
    std.debug.assert(encoded + 512 <= max_frame_bytes);
}

pub const ErrorCode = enum {
    /// Sequence gap, a frame that did not open, or an unknown peer: start over
    /// with `ctl-open`.
    bad_session,
    /// The host does not speak the `v` the controller asked for.
    unsupported_version,
    /// The host already serves its maximum number of controllers.
    busy,
    /// A code this build does not know (sent by a newer host).
    unknown,

    pub fn label(self: ErrorCode) []const u8 {
        return switch (self) {
            .bad_session => "bad-session",
            .unsupported_version => "unsupported-version",
            .busy => "busy",
            .unknown => "unknown",
        };
    }

    pub fn parse(s: []const u8) ErrorCode {
        inline for (.{ ErrorCode.bad_session, ErrorCode.unsupported_version, ErrorCode.busy }) |code| {
            if (std.mem.eql(u8, s, code.label())) return code;
        }
        return .unknown;
    }
};

/// `peer` is "" on a frame a controller sends: the relay stamps it. `data` is
/// the raw sealed bytes; base64 exists only on the wire.
pub const Frame = union(enum) {
    open: Open,
    open_ack: OpenAck,
    req: Req,
    res: Res,
    err: Err,
    peer_closed: PeerClosed,

    pub const Open = struct {
        peer: []const u8 = "",
        version: u32 = PROTOCOL_VERSION,
        key_id: remote_crypto.KeyId,
        nc: remote_crypto.HandshakeNonce,
    };
    pub const OpenAck = struct {
        peer: []const u8 = "",
        nh: remote_crypto.HandshakeNonce,
        data: []const u8,
    };
    pub const Req = struct {
        peer: []const u8 = "",
        seq: u64,
        data: []const u8,
    };
    pub const Res = struct {
        peer: []const u8 = "",
        seq: u64,
        part: u32 = 0,
        last: bool = true,
        data: []const u8,
    };
    pub const Err = struct {
        peer: []const u8 = "",
        /// The request the error answers, or 0 when it answers `ctl-open`.
        seq: u64 = 0,
        code: ErrorCode,
    };
    pub const PeerClosed = struct {
        peer: []const u8,
    };

    pub fn typeName(self: Frame) []const u8 {
        return switch (self) {
            .open => "ctl-open",
            .open_ack => "ctl-open-ack",
            .req => "ctl-req",
            .res => "ctl-res",
            .err => "ctl-error",
            .peer_closed => "ctl-peer-closed",
        };
    }

    pub fn peer(self: Frame) []const u8 {
        return switch (self) {
            inline else => |f| f.peer,
        };
    }
};

pub const EncodeError = error{ OutOfMemory, InvalidPeer, InvalidSeq, FrameTooLarge };
pub const ParseError = error{ OutOfMemory, NotCtlFrame, InvalidFrame, FrameTooLarge };

/// Cheap test for "is this relay message ours", for the message hub: it routes
/// on the type before anything is parsed.
pub fn looksLikeCtl(message: []const u8) bool {
    return std.mem.indexOf(u8, message, "\"type\":\"ctl-") != null;
}

/// How many `ctl-res` frames a response of `plain_len` bytes takes. An empty
/// response still takes one.
pub fn fragmentCount(plain_len: usize) u32 {
    if (plain_len == 0) return 1;
    return @intCast((plain_len + max_fragment_plain - 1) / max_fragment_plain);
}

/// The plaintext of fragment `part` (0-based).
pub fn fragment(plain: []const u8, part: u32) []const u8 {
    const start = @as(usize, part) * max_fragment_plain;
    if (start >= plain.len) return plain[plain.len..];
    return plain[start..@min(plain.len, start + max_fragment_plain)];
}

/// One JSON object, no trailing newline (a WebSocket text message). Caller
/// frees.
pub fn encode(allocator: std.mem.Allocator, frame: Frame) EncodeError![]u8 {
    const peer_id = frame.peer();
    if (peer_id.len != 0 and !validPeer(peer_id)) return error.InvalidPeer;
    // The relay only ever adds a peer id to a controller's frame, but
    // `ctl-peer-closed` is meaningless without one.
    if (frame == .peer_closed and peer_id.len == 0) return error.InvalidPeer;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "{{\"type\":\"{s}\"", .{frame.typeName()});
    if (peer_id.len != 0) try out.print(allocator, ",\"peer\":\"{s}\"", .{peer_id});

    switch (frame) {
        .open => |f| {
            try out.print(allocator, ",\"v\":{d},\"keyId\":\"{s}\",\"nc\":\"{s}\"", .{
                f.version,
                f.key_id,
                std.fmt.bytesToHex(f.nc, .lower),
            });
        },
        .open_ack => |f| {
            try out.print(allocator, ",\"nh\":\"{s}\"", .{std.fmt.bytesToHex(f.nh, .lower)});
            try appendData(allocator, &out, f.data);
        },
        .req => |f| {
            try appendSeq(allocator, &out, f.seq);
            try appendData(allocator, &out, f.data);
        },
        .res => |f| {
            try appendSeq(allocator, &out, f.seq);
            try out.print(allocator, ",\"part\":{d},\"last\":{}", .{ f.part, f.last });
            try appendData(allocator, &out, f.data);
        },
        .err => |f| {
            if (f.seq > remote_crypto.max_seq) return error.InvalidSeq;
            if (f.seq != 0) try out.print(allocator, ",\"seq\":{d}", .{f.seq});
            try out.print(allocator, ",\"code\":\"{s}\"", .{f.code.label()});
        },
        .peer_closed => {},
    }
    try out.append(allocator, '}');
    const stamp_room = if (peer_id.len == 0) peer_stamp_room else 0;
    if (out.items.len + stamp_room > max_frame_bytes) return error.FrameTooLarge;
    return out.toOwnedSlice(allocator);
}

fn appendSeq(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), seq: u64) EncodeError!void {
    if (seq == 0 or seq > remote_crypto.max_seq) return error.InvalidSeq;
    try out.print(allocator, ",\"seq\":{d}", .{seq});
}

fn appendData(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), data: []const u8) EncodeError!void {
    const encoder = std.base64.standard.Encoder;
    try out.appendSlice(allocator, ",\"data\":\"");
    const start = out.items.len;
    try out.resize(allocator, start + encoder.calcSize(data.len));
    _ = encoder.encode(out.items[start..], data);
    try out.append(allocator, '"');
}

/// A parsed frame. Every slice in `frame` lives in `arena`.
pub const Parsed = struct {
    arena: std.heap.ArenaAllocator,
    frame: Frame,

    pub fn deinit(self: *Parsed) void {
        self.arena.deinit();
    }
};

/// Parse one relay message. `error.NotCtlFrame` means a well-formed message of
/// another type (not an error for the caller's transport); `error.InvalidFrame`
/// means one of ours that is malformed.
pub fn parse(allocator: std.mem.Allocator, message: []const u8) ParseError!Parsed {
    if (message.len > max_frame_bytes) return error.FrameTooLarge;

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    const value = std.json.parseFromSliceLeaky(std.json.Value, a, message, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidFrame,
    };
    if (value != .object) return error.InvalidFrame;
    const obj = value.object;

    const type_name = stringField(obj, "type") orelse return error.InvalidFrame;
    if (!std.mem.startsWith(u8, type_name, "ctl-")) return error.NotCtlFrame;

    const peer_id = stringField(obj, "peer") orelse "";
    if (peer_id.len != 0 and !validPeer(peer_id)) return error.InvalidFrame;

    const frame: Frame = if (std.mem.eql(u8, type_name, "ctl-open")) .{ .open = .{
        .peer = peer_id,
        .version = try uintField(u32, obj, "v", std.math.maxInt(u32)),
        .key_id = try keyIdField(obj, "keyId"),
        .nc = try nonceField(obj, "nc"),
    } } else if (std.mem.eql(u8, type_name, "ctl-open-ack")) .{ .open_ack = .{
        .peer = peer_id,
        .nh = try nonceField(obj, "nh"),
        .data = try dataField(a, obj),
    } } else if (std.mem.eql(u8, type_name, "ctl-req")) .{ .req = .{
        .peer = peer_id,
        .seq = try seqField(obj),
        .data = try dataField(a, obj),
    } } else if (std.mem.eql(u8, type_name, "ctl-res")) .{ .res = .{
        .peer = peer_id,
        .seq = try seqField(obj),
        .part = try uintField(u32, obj, "part", std.math.maxInt(u32)),
        .last = try boolField(obj, "last"),
        .data = try dataField(a, obj),
    } } else if (std.mem.eql(u8, type_name, "ctl-error")) .{ .err = .{
        .peer = peer_id,
        .seq = if (obj.get("seq") == null) 0 else try uintField(u64, obj, "seq", remote_crypto.max_seq),
        .code = ErrorCode.parse(stringField(obj, "code") orelse return error.InvalidFrame),
    } } else if (std.mem.eql(u8, type_name, "ctl-peer-closed")) blk: {
        if (peer_id.len == 0) return error.InvalidFrame;
        break :blk .{ .peer_closed = .{ .peer = peer_id } };
    } else return error.InvalidFrame;

    return .{ .arena = arena, .frame = frame };
}

fn validPeer(peer: []const u8) bool {
    if (peer.len == 0 or peer.len > max_peer_len) return false;
    for (peer) |c| switch (c) {
        '0'...'9', 'a'...'z', 'A'...'Z', '-', '_' => {},
        else => return false,
    };
    return true;
}

fn stringField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn uintField(comptime T: type, obj: std.json.ObjectMap, key: []const u8, max: T) ParseError!T {
    const v = obj.get(key) orelse return error.InvalidFrame;
    if (v != .integer or v.integer < 0) return error.InvalidFrame;
    if (@as(u64, @intCast(v.integer)) > max) return error.InvalidFrame;
    return @intCast(v.integer);
}

fn seqField(obj: std.json.ObjectMap) ParseError!u64 {
    const seq = try uintField(u64, obj, "seq", remote_crypto.max_seq);
    if (seq == 0) return error.InvalidFrame;
    return seq;
}

fn boolField(obj: std.json.ObjectMap, key: []const u8) ParseError!bool {
    const v = obj.get(key) orelse return error.InvalidFrame;
    return if (v == .bool) v.bool else error.InvalidFrame;
}

fn keyIdField(obj: std.json.ObjectMap, key: []const u8) ParseError!remote_crypto.KeyId {
    const text = stringField(obj, key) orelse return error.InvalidFrame;
    if (text.len != remote_crypto.KEY_ID_LEN) return error.InvalidFrame;
    for (text) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return error.InvalidFrame,
    };
    return text[0..remote_crypto.KEY_ID_LEN].*;
}

fn nonceField(obj: std.json.ObjectMap, key: []const u8) ParseError!remote_crypto.HandshakeNonce {
    const text = stringField(obj, key) orelse return error.InvalidFrame;
    if (text.len != remote_crypto.HANDSHAKE_NONCE_LEN * 2) return error.InvalidFrame;
    var nonce: remote_crypto.HandshakeNonce = undefined;
    _ = std.fmt.hexToBytes(&nonce, text) catch return error.InvalidFrame;
    return nonce;
}

fn dataField(arena: std.mem.Allocator, obj: std.json.ObjectMap) ParseError![]const u8 {
    const text = stringField(obj, "data") orelse return error.InvalidFrame;
    const decoder = std.base64.standard.Decoder;
    const len = decoder.calcSizeForSlice(text) catch return error.InvalidFrame;
    const out = try arena.alloc(u8, len);
    decoder.decode(out, text) catch return error.InvalidFrame;
    return out;
}

// ---- tests ----
const t = std.testing;

const test_nonce: remote_crypto.HandshakeNonce = .{ 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f };
const test_key_id: remote_crypto.KeyId = "630dcd2966c43366".*;

fn roundTrip(frame: Frame) !Parsed {
    const text = try encode(t.allocator, frame);
    defer t.allocator.free(text);
    return parse(t.allocator, text);
}

test "the wire form of every frame is the documented one" {
    const cases = [_]struct { frame: Frame, json: []const u8 }{
        .{
            .frame = .{ .open = .{ .key_id = test_key_id, .nc = test_nonce } },
            .json = "{\"type\":\"ctl-open\",\"v\":1,\"keyId\":\"630dcd2966c43366\",\"nc\":\"000102030405060708090a0b0c0d0e0f\"}",
        },
        .{
            .frame = .{ .open_ack = .{ .peer = "a1b2c3d4", .nh = test_nonce, .data = "abc" } },
            .json = "{\"type\":\"ctl-open-ack\",\"peer\":\"a1b2c3d4\",\"nh\":\"000102030405060708090a0b0c0d0e0f\",\"data\":\"YWJj\"}",
        },
        .{
            .frame = .{ .req = .{ .seq = 7, .data = "ab" } },
            .json = "{\"type\":\"ctl-req\",\"seq\":7,\"data\":\"YWI=\"}",
        },
        .{
            .frame = .{ .res = .{ .peer = "a1b2c3d4", .seq = 7, .part = 2, .last = false, .data = "" } },
            .json = "{\"type\":\"ctl-res\",\"peer\":\"a1b2c3d4\",\"seq\":7,\"part\":2,\"last\":false,\"data\":\"\"}",
        },
        .{
            .frame = .{ .err = .{ .peer = "a1b2c3d4", .seq = 7, .code = .bad_session } },
            .json = "{\"type\":\"ctl-error\",\"peer\":\"a1b2c3d4\",\"seq\":7,\"code\":\"bad-session\"}",
        },
        .{
            .frame = .{ .err = .{ .peer = "a1b2c3d4", .code = .busy } },
            .json = "{\"type\":\"ctl-error\",\"peer\":\"a1b2c3d4\",\"code\":\"busy\"}",
        },
        .{
            .frame = .{ .peer_closed = .{ .peer = "a1b2c3d4" } },
            .json = "{\"type\":\"ctl-peer-closed\",\"peer\":\"a1b2c3d4\"}",
        },
    };
    for (cases) |case| {
        const text = try encode(t.allocator, case.frame);
        defer t.allocator.free(text);
        try t.expectEqualStrings(case.json, text);
        try t.expect(looksLikeCtl(text));
    }
}

test "frames round-trip through encode and parse" {
    {
        var p = try roundTrip(.{ .open = .{ .key_id = test_key_id, .nc = test_nonce } });
        defer p.deinit();
        try t.expectEqualStrings("", p.frame.open.peer);
        try t.expectEqual(PROTOCOL_VERSION, p.frame.open.version);
        try t.expectEqualStrings(&test_key_id, &p.frame.open.key_id);
        try t.expectEqualSlices(u8, &test_nonce, &p.frame.open.nc);
    }
    {
        var p = try roundTrip(.{ .open_ack = .{ .peer = "a1b2c3d4", .nh = test_nonce, .data = "\x00\xff\x10sealed" } });
        defer p.deinit();
        try t.expectEqualStrings("a1b2c3d4", p.frame.open_ack.peer);
        try t.expectEqualSlices(u8, &test_nonce, &p.frame.open_ack.nh);
        try t.expectEqualSlices(u8, "\x00\xff\x10sealed", p.frame.open_ack.data);
    }
    {
        var p = try roundTrip(.{ .req = .{ .peer = "p-1_X", .seq = remote_crypto.max_seq, .data = "x" } });
        defer p.deinit();
        try t.expectEqualStrings("p-1_X", p.frame.req.peer);
        try t.expectEqual(remote_crypto.max_seq, p.frame.req.seq);
        try t.expectEqualSlices(u8, "x", p.frame.req.data);
    }
    {
        var p = try roundTrip(.{ .res = .{ .peer = "a1", .seq = 3, .part = 4, .last = true, .data = "" } });
        defer p.deinit();
        try t.expectEqual(@as(u64, 3), p.frame.res.seq);
        try t.expectEqual(@as(u32, 4), p.frame.res.part);
        try t.expect(p.frame.res.last);
        try t.expectEqual(@as(usize, 0), p.frame.res.data.len);
    }
    {
        var p = try roundTrip(.{ .err = .{ .peer = "a1", .code = .unsupported_version } });
        defer p.deinit();
        try t.expectEqual(@as(u64, 0), p.frame.err.seq);
        try t.expectEqual(ErrorCode.unsupported_version, p.frame.err.code);
    }
    {
        var p = try roundTrip(.{ .peer_closed = .{ .peer = "a1" } });
        defer p.deinit();
        try t.expectEqualStrings("a1", p.frame.peer_closed.peer);
        try t.expectEqualStrings("a1", p.frame.peer());
    }
}

test "parse accepts the relay's re-serialized form: reordered keys, stamped peer, extra fields" {
    var p = try parse(t.allocator, "{ \"peer\": \"a1b2c3d4\", \"data\": \"YWI=\", \"seq\": 9, \"future\": [1,2], \"type\": \"ctl-req\" }");
    defer p.deinit();
    try t.expectEqualStrings("a1b2c3d4", p.frame.req.peer);
    try t.expectEqual(@as(u64, 9), p.frame.req.seq);
    try t.expectEqualSlices(u8, "ab", p.frame.req.data);
}

test "a sealed request survives the envelope" {
    const key = remote_crypto.randomKey();
    const sealed = try remote_crypto.seal(t.allocator, key, remote_crypto.Aad.request(1).slice(), "{\"cmd\":\"panes\"}\n");
    defer t.allocator.free(sealed);

    var p = try roundTrip(.{ .req = .{ .seq = 1, .data = sealed } });
    defer p.deinit();
    const plain = try remote_crypto.open(t.allocator, key, remote_crypto.Aad.request(p.frame.req.seq).slice(), p.frame.req.data);
    defer t.allocator.free(plain);
    try t.expectEqualStrings("{\"cmd\":\"panes\"}\n", plain);
}

test "parse tells other relay messages apart from malformed ctl frames" {
    try t.expectError(error.NotCtlFrame, parse(t.allocator, "{\"type\":\"input-bytes\",\"surfaceId\":\"0000000000000001\",\"data\":\"0d\"}"));
    try t.expectError(error.NotCtlFrame, parse(t.allocator, "{\"type\":\"peer-status\",\"wisptermConnected\":true}"));
    try t.expect(!looksLikeCtl("{\"type\":\"layout\",\"tabs\":[]}"));

    const bad = [_][]const u8{
        "not json",
        "[]",
        "{}",
        "{\"type\":7}",
        "{\"type\":\"ctl-nope\"}",
        // ctl-open: missing / malformed fields
        "{\"type\":\"ctl-open\",\"keyId\":\"630dcd2966c43366\",\"nc\":\"000102030405060708090a0b0c0d0e0f\"}",
        "{\"type\":\"ctl-open\",\"v\":-1,\"keyId\":\"630dcd2966c43366\",\"nc\":\"000102030405060708090a0b0c0d0e0f\"}",
        "{\"type\":\"ctl-open\",\"v\":1,\"keyId\":\"630DCD2966C43366\",\"nc\":\"000102030405060708090a0b0c0d0e0f\"}",
        "{\"type\":\"ctl-open\",\"v\":1,\"keyId\":\"630dcd29\",\"nc\":\"000102030405060708090a0b0c0d0e0f\"}",
        "{\"type\":\"ctl-open\",\"v\":1,\"keyId\":\"630dcd2966c43366\",\"nc\":\"0001\"}",
        "{\"type\":\"ctl-open\",\"v\":1,\"keyId\":\"630dcd2966c43366\",\"nc\":\"zz0102030405060708090a0b0c0d0e0f\"}",
        // ctl-req: seq must be 1..max_seq, data must be base64
        "{\"type\":\"ctl-req\",\"data\":\"YWI=\"}",
        "{\"type\":\"ctl-req\",\"seq\":0,\"data\":\"YWI=\"}",
        "{\"type\":\"ctl-req\",\"seq\":-3,\"data\":\"YWI=\"}",
        "{\"type\":\"ctl-req\",\"seq\":\"1\",\"data\":\"YWI=\"}",
        "{\"type\":\"ctl-req\",\"seq\":9007199254740992,\"data\":\"YWI=\"}",
        "{\"type\":\"ctl-req\",\"seq\":1}",
        "{\"type\":\"ctl-req\",\"seq\":1,\"data\":\"***\"}",
        "{\"type\":\"ctl-req\",\"seq\":1,\"data\":\"YWI\"}",
        // ctl-res: part and last are required
        "{\"type\":\"ctl-res\",\"seq\":1,\"last\":true,\"data\":\"\"}",
        "{\"type\":\"ctl-res\",\"seq\":1,\"part\":0,\"data\":\"\"}",
        "{\"type\":\"ctl-res\",\"seq\":1,\"part\":0,\"last\":1,\"data\":\"\"}",
        // ctl-error / ctl-peer-closed
        "{\"type\":\"ctl-error\",\"peer\":\"a1\"}",
        "{\"type\":\"ctl-peer-closed\"}",
        // peer ids are short and plain
        "{\"type\":\"ctl-peer-closed\",\"peer\":\"a b\"}",
        "{\"type\":\"ctl-peer-closed\",\"peer\":\"0123456789012345678901234567890123\"}",
    };
    for (bad) |message| {
        t.expectError(error.InvalidFrame, parse(t.allocator, message)) catch |err| {
            std.debug.print("accepted or misreported: {s}\n", .{message});
            return err;
        };
    }
}

test "an error code from a newer host parses as unknown" {
    var p = try parse(t.allocator, "{\"type\":\"ctl-error\",\"peer\":\"a1\",\"code\":\"rate-limited\"}");
    defer p.deinit();
    try t.expectEqual(ErrorCode.unknown, p.frame.err.code);
}

test "encode refuses a bad peer, a bad sequence number and an oversized frame" {
    try t.expectError(error.InvalidPeer, encode(t.allocator, .{ .req = .{ .peer = "has space", .seq = 1, .data = "" } }));
    try t.expectError(error.InvalidPeer, encode(t.allocator, .{ .req = .{ .peer = "quote\"", .seq = 1, .data = "" } }));
    try t.expectError(error.InvalidPeer, encode(t.allocator, .{ .peer_closed = .{ .peer = "" } }));
    try t.expectError(error.InvalidSeq, encode(t.allocator, .{ .req = .{ .seq = 0, .data = "" } }));
    try t.expectError(error.InvalidSeq, encode(t.allocator, .{ .res = .{ .seq = remote_crypto.max_seq + 1, .data = "" } }));
    try t.expectError(error.InvalidSeq, encode(t.allocator, .{ .err = .{ .seq = remote_crypto.max_seq + 1, .code = .busy } }));

    const huge = try t.allocator.alloc(u8, max_frame_bytes);
    defer t.allocator.free(huge);
    @memset(huge, 0);
    try t.expectError(error.FrameTooLarge, encode(t.allocator, .{ .req = .{ .seq = 1, .data = huge } }));

    const padded = try t.allocator.alloc(u8, max_frame_bytes + 1);
    defer t.allocator.free(padded);
    @memset(padded, ' ');
    try t.expectError(error.FrameTooLarge, parse(t.allocator, padded));
}

test "a controller frame leaves room for the peer id the relay adds" {
    const envelope = "{\"type\":\"ctl-req\",\"seq\":1,\"data\":\"\"}".len;
    const room = max_frame_bytes - envelope - peer_stamp_room;
    const n = room / 4 * 3; // the most data whose base64 fits in `room`
    const data = try t.allocator.alloc(u8, n + 1);
    defer t.allocator.free(data);
    @memset(data, 0xa5);

    try t.expectError(error.FrameTooLarge, encode(t.allocator, .{ .req = .{ .seq = 1, .data = data } }));
    const text = try encode(t.allocator, .{ .req = .{ .seq = 1, .data = data[0..n] } });
    defer t.allocator.free(text);

    // What the host receives: the same frame, stamped with the longest id.
    const stamped = try t.allocator.print("{s},\"peer\":\"{s}\"}}", .{
        text[0 .. text.len - 1],
        "0123456789abcdef0123456789abcdef",
    });
    defer t.allocator.free(stamped);
    try t.expect(stamped.len <= max_frame_bytes);
    var p = try parse(t.allocator, stamped);
    defer p.deinit();
    try t.expectEqual(n, p.frame.req.data.len);
    try t.expectEqualStrings("0123456789abcdef0123456789abcdef", p.frame.req.peer);

    // A frame that already names its peer (the host's) is not stamped again.
    const host_frame = try encode(t.allocator, .{ .res = .{ .peer = "a1b2c3d4", .seq = 1, .data = data[0..n] } });
    defer t.allocator.free(host_frame);
}

test "a full sealed fragment fits one frame" {
    const plain = try t.allocator.alloc(u8, max_fragment_plain);
    defer t.allocator.free(plain);
    @memset(plain, 'x');
    const key = remote_crypto.randomKey();
    const sealed = try remote_crypto.seal(t.allocator, key, remote_crypto.Aad.response(remote_crypto.max_seq, 0).slice(), plain);
    defer t.allocator.free(sealed);
    const text = try encode(t.allocator, .{ .res = .{
        .peer = "0123456789abcdef0123456789abcdef",
        .seq = remote_crypto.max_seq,
        .part = std.math.maxInt(u32),
        .last = false,
        .data = sealed,
    } });
    defer t.allocator.free(text);
    try t.expect(text.len <= max_frame_bytes);
}

test "fragments cover a response exactly once, and an empty one takes a single frame" {
    try t.expectEqual(@as(u32, 1), fragmentCount(0));
    try t.expectEqual(@as(u32, 1), fragmentCount(1));
    try t.expectEqual(@as(u32, 1), fragmentCount(max_fragment_plain));
    try t.expectEqual(@as(u32, 2), fragmentCount(max_fragment_plain + 1));
    try t.expectEqual(@as(usize, 0), fragment("", 0).len);

    const plain = try t.allocator.alloc(u8, max_fragment_plain * 2 + 5);
    defer t.allocator.free(plain);
    for (plain, 0..) |*b, i| b.* = @truncate(i *% 31);

    var joined: std.ArrayListUnmanaged(u8) = .empty;
    defer joined.deinit(t.allocator);
    const count = fragmentCount(plain.len);
    try t.expectEqual(@as(u32, 3), count);
    for (0..count) |part| {
        const piece = fragment(plain, @intCast(part));
        try t.expect(piece.len <= max_fragment_plain);
        try t.expect(piece.len > 0);
        try joined.appendSlice(t.allocator, piece);
    }
    try t.expectEqualSlices(u8, plain, joined.items);
    try t.expectEqual(@as(usize, 0), fragment(plain, count).len);
}
