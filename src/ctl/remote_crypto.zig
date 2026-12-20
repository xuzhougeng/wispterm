//! End-to-end layer of ctl-over-relay: what the relay carries between a
//! controller and a host is sealed here, so the relay (and anyone who knows
//! the session key) sees only ciphertext, sequence numbers and frame sizes.
//! Spec: docs/protocols/device-control.md
//!
//! Two paired devices share a 32-byte pairing key `K`. Each connection mixes
//! a fresh nonce from both sides into a session key
//!
//!     Ks = HKDF-SHA256(ikm = K, salt = nc ‖ nh, info = "wispterm-ctl-v1")
//!
//! so nothing recorded from an earlier session opens under a later one. Frames
//! are XChaCha20-Poly1305 with a random nonce; the associated data names the
//! direction and the sequence number, so a frame cannot be replayed, reordered
//! or reflected back to its sender.
//!
//! The same AEAD as sync/crypto.zig, deliberately not shared with it: that
//! module's magic, error names and passphrase KDF are sync's own.
//!
//! Pure apart from the random source in `runtime.zig`.
const std = @import("std");
const app_io = @import("../runtime.zig");

const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;
const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const KEY_LEN = 32;
pub const Key = [KEY_LEN]u8;

/// One side's contribution to the session key (`nc` / `nh`).
pub const HANDSHAKE_NONCE_LEN = 16;
pub const HandshakeNonce = [HANDSHAKE_NONCE_LEN]u8;

/// Lowercase hex of the first 8 bytes of SHA-256(K). Sent in the clear so a
/// host can pick the right pairing key; reveals nothing usable about `K`.
pub const KEY_ID_LEN = 16;
pub const KeyId = [KEY_ID_LEN]u8;

/// Bytes `seal` adds to a plaintext: the nonce in front, the tag behind.
pub const overhead = Aead.nonce_length + Aead.tag_length;

const SESSION_INFO = "wispterm-ctl-v1";

pub const OpenError = error{
    /// Shorter than a nonce plus a tag: not a sealed frame at all.
    Truncated,
    /// Wrong key, wrong associated data, or modified ciphertext.
    AuthenticationFailed,
    OutOfMemory,
};

pub fn randomKey() Key {
    var key: Key = undefined;
    app_io.randomBytes(&key);
    return key;
}

pub fn randomHandshakeNonce() HandshakeNonce {
    var nonce: HandshakeNonce = undefined;
    app_io.randomBytes(&nonce);
    return nonce;
}

/// Overwrite a key that is no longer needed.
pub fn wipe(key: *Key) void {
    std.crypto.secureZero(u8, key);
}

pub fn keyId(key: Key) KeyId {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(&key, &digest, .{});
    return std.fmt.bytesToHex(digest[0..8].*, .lower);
}

pub fn deriveSessionKey(pairing: Key, nc: HandshakeNonce, nh: HandshakeNonce) Key {
    const salt = nc ++ nh;
    const prk = Hkdf.extract(&salt, &pairing);
    var session: Key = undefined;
    Hkdf.expand(&session, SESSION_INFO, prk);
    return session;
}

/// Associated data of one frame. Built on the stack; `slice()` borrows it.
pub const Aad = struct {
    buf: [48]u8 = undefined,
    len: u8 = 0,

    pub fn slice(self: *const Aad) []const u8 {
        return self.buf[0..self.len];
    }

    /// The host's handshake reply (`ctl-open-ack`).
    pub fn ack() Aad {
        return format("wctl1:ack", .{});
    }

    /// A controller-to-host request.
    pub fn request(seq: u64) Aad {
        return format("wctl1:c2h:{d}", .{seq});
    }

    /// One fragment of a host-to-controller response.
    pub fn response(seq: u64, part: u32) Aad {
        return format("wctl1:h2c:{d}:{d}", .{ seq, part });
    }

    fn format(comptime fmt: []const u8, args: anytype) Aad {
        var aad: Aad = .{};
        // The longest form is "wctl1:h2c:" + 20 + ":" + 10 digits = 41 bytes.
        const text = std.mem.print(&aad.buf, fmt, args) catch unreachable;
        aad.len = @intCast(text.len);
        return aad;
    }
};

/// Seal `plaintext` as nonce ‖ ciphertext ‖ tag. Caller frees.
pub fn seal(allocator: std.mem.Allocator, key: Key, aad: []const u8, plaintext: []const u8) error{OutOfMemory}![]u8 {
    var nonce: [Aead.nonce_length]u8 = undefined;
    app_io.randomBytes(&nonce);
    return sealWithNonce(allocator, key, aad, plaintext, nonce);
}

fn sealWithNonce(
    allocator: std.mem.Allocator,
    key: Key,
    aad: []const u8,
    plaintext: []const u8,
    nonce: [Aead.nonce_length]u8,
) error{OutOfMemory}![]u8 {
    const out = try allocator.alloc(u8, overhead + plaintext.len);
    @memcpy(out[0..Aead.nonce_length], &nonce);
    const ciphertext = out[Aead.nonce_length..][0..plaintext.len];
    const tag = out[Aead.nonce_length + plaintext.len ..][0..Aead.tag_length];
    Aead.encrypt(ciphertext, tag, plaintext, aad, nonce, key);
    return out;
}

/// Open a frame sealed by `seal` under the same key and associated data.
/// Caller frees.
pub fn open(allocator: std.mem.Allocator, key: Key, aad: []const u8, sealed: []const u8) OpenError![]u8 {
    if (sealed.len < overhead) return error.Truncated;
    const plain_len = sealed.len - overhead;
    const out = try allocator.alloc(u8, plain_len);
    errdefer allocator.free(out);
    Aead.decrypt(
        out,
        sealed[Aead.nonce_length..][0..plain_len],
        sealed[Aead.nonce_length + plain_len ..][0..Aead.tag_length].*,
        aad,
        sealed[0..Aead.nonce_length].*,
        key,
    ) catch return error.AuthenticationFailed;
    return out;
}

/// Highest sequence number a session may use. The relay is JavaScript and
/// re-serializes every envelope, so a number has to survive a round trip
/// through an IEEE double (2^53 - 1).
pub const max_seq: u64 = (1 << 53) - 1;

/// Request numbering of one session, starting at 1. The sender calls `next`;
/// the receiver checks `isNext` and calls `commit` only once the frame has
/// also opened, so a forged frame cannot move the counter.
pub const Seq = struct {
    last: u64 = 0,

    /// The number for the next request, or null when the counter is spent
    /// (the session must be re-established).
    pub fn next(self: *Seq) ?u64 {
        if (self.last >= max_seq) return null;
        self.last += 1;
        return self.last;
    }

    pub fn isNext(self: Seq, seq: u64) bool {
        return self.last < max_seq and seq == self.last + 1;
    }

    pub fn commit(self: *Seq) void {
        self.last += 1;
    }
};

// ---- tests ----
const t = std.testing;

const test_key: Key = blk: {
    var k: Key = undefined;
    for (&k, 0..) |*b, i| b.* = @intCast(i);
    break :blk k;
};
const test_nc: HandshakeNonce = @splat(0x11);
const test_nh: HandshakeNonce = @splat(0x22);

test "keyId and session key match the documented derivation" {
    // Fixed vectors: a second implementation must reproduce exactly these.
    try t.expectEqualStrings("630dcd2966c43366", &keyId(test_key));
    const ks = deriveSessionKey(test_key, test_nc, test_nh);
    try t.expectEqualStrings(
        "4c84bfdce594c7308cb814388dd855006d1ba65de4c7d172ffe10377435871f6",
        &std.fmt.bytesToHex(ks, .lower),
    );
}

test "session key changes with either nonce and with the pairing key" {
    const base = deriveSessionKey(test_key, test_nc, test_nh);
    const other_nc: HandshakeNonce = @splat(0x12);
    const other_nh: HandshakeNonce = @splat(0x23);
    var other_key = test_key;
    other_key[31] ^= 1;

    try t.expect(!std.mem.eql(u8, &base, &deriveSessionKey(test_key, other_nc, test_nh)));
    try t.expect(!std.mem.eql(u8, &base, &deriveSessionKey(test_key, test_nc, other_nh)));
    try t.expect(!std.mem.eql(u8, &base, &deriveSessionKey(other_key, test_nc, test_nh)));
    // The two nonces are not interchangeable.
    try t.expect(!std.mem.eql(u8, &base, &deriveSessionKey(test_key, test_nh, test_nc)));
    try t.expect(!std.mem.eql(u8, &base, &test_key));
    try t.expect(!std.mem.eql(u8, &keyId(test_key), &keyId(other_key)));
}

test "aad spells out direction, sequence and fragment" {
    try t.expectEqualStrings("wctl1:ack", Aad.ack().slice());
    try t.expectEqualStrings("wctl1:c2h:7", Aad.request(7).slice());
    try t.expectEqualStrings("wctl1:h2c:7:0", Aad.response(7, 0).slice());
    // The longest values still fit the buffer.
    const max = Aad.response(std.math.maxInt(u64), std.math.maxInt(u32));
    try t.expectEqualStrings("wctl1:h2c:18446744073709551615:4294967295", max.slice());
}

test "seal then open round-trips, including an empty plaintext" {
    const ks = deriveSessionKey(test_key, test_nc, test_nh);
    const aad = Aad.request(1);

    const sealed = try seal(t.allocator, ks, aad.slice(), "{\"cmd\":\"panes\"}\n");
    defer t.allocator.free(sealed);
    try t.expectEqual("{\"cmd\":\"panes\"}\n".len + overhead, sealed.len);
    const plain = try open(t.allocator, ks, aad.slice(), sealed);
    defer t.allocator.free(plain);
    try t.expectEqualStrings("{\"cmd\":\"panes\"}\n", plain);

    const empty = try seal(t.allocator, ks, aad.slice(), "");
    defer t.allocator.free(empty);
    const empty_plain = try open(t.allocator, ks, aad.slice(), empty);
    defer t.allocator.free(empty_plain);
    try t.expectEqual(@as(usize, 0), empty_plain.len);
}

test "the nonce leads the frame and is fresh for every seal" {
    const nonce: [Aead.nonce_length]u8 = @splat(0xab);
    const fixed = try sealWithNonce(t.allocator, test_key, "aad", "hello", nonce);
    defer t.allocator.free(fixed);
    try t.expectEqualSlices(u8, &nonce, fixed[0..Aead.nonce_length]);
    try t.expect(std.mem.indexOf(u8, fixed, "hello") == null);

    const a = try seal(t.allocator, test_key, "aad", "hello");
    defer t.allocator.free(a);
    const b = try seal(t.allocator, test_key, "aad", "hello");
    defer t.allocator.free(b);
    try t.expect(!std.mem.eql(u8, a, b));
}

test "open rejects a wrong key, wrong associated data, tampering and truncation" {
    const ks = deriveSessionKey(test_key, test_nc, test_nh);
    const sealed = try seal(t.allocator, ks, Aad.request(3).slice(), "send-text");
    defer t.allocator.free(sealed);

    var wrong = ks;
    wrong[0] ^= 1;
    try t.expectError(error.AuthenticationFailed, open(t.allocator, wrong, Aad.request(3).slice(), sealed));
    // Replayed under another sequence number.
    try t.expectError(error.AuthenticationFailed, open(t.allocator, ks, Aad.request(4).slice(), sealed));
    // Reflected back as a response.
    try t.expectError(error.AuthenticationFailed, open(t.allocator, ks, Aad.response(3, 0).slice(), sealed));

    const tampered = try t.allocator.dupe(u8, sealed);
    defer t.allocator.free(tampered);
    for ([_]usize{ 0, Aead.nonce_length, tampered.len - 1 }) |i| {
        tampered[i] ^= 0x80;
        try t.expectError(error.AuthenticationFailed, open(t.allocator, ks, Aad.request(3).slice(), tampered));
        tampered[i] ^= 0x80;
    }

    try t.expectError(error.Truncated, open(t.allocator, ks, Aad.request(3).slice(), sealed[0 .. overhead - 1]));
    try t.expectError(error.Truncated, open(t.allocator, ks, Aad.request(3).slice(), ""));
}

test "a frame from an earlier session does not open in a later one" {
    const old = deriveSessionKey(test_key, test_nc, test_nh);
    const sealed = try seal(t.allocator, old, Aad.request(1).slice(), "rm -rf\n");
    defer t.allocator.free(sealed);

    // Same controller nonce replayed; the host answers with a fresh one.
    const fresh_nh: HandshakeNonce = @splat(0x33);
    const new = deriveSessionKey(test_key, test_nc, fresh_nh);
    try t.expectError(error.AuthenticationFailed, open(t.allocator, new, Aad.request(1).slice(), sealed));
}

test "handshake: both sides derive the same key and the ack proves the host" {
    const nc = randomHandshakeNonce();
    const nh = randomHandshakeNonce();
    const pairing = randomKey();

    const host_ks = deriveSessionKey(pairing, nc, nh);
    const ack = try seal(t.allocator, host_ks, Aad.ack().slice(), "{\"access\":\"read\"}");
    defer t.allocator.free(ack);

    const controller_ks = deriveSessionKey(pairing, nc, nh);
    const body = try open(t.allocator, controller_ks, Aad.ack().slice(), ack);
    defer t.allocator.free(body);
    try t.expectEqualStrings("{\"access\":\"read\"}", body);

    // A host without the pairing key cannot produce an ack that opens.
    const impostor = deriveSessionKey(randomKey(), nc, nh);
    const forged = try seal(t.allocator, impostor, Aad.ack().slice(), "{\"access\":\"write\"}");
    defer t.allocator.free(forged);
    try t.expectError(error.AuthenticationFailed, open(t.allocator, controller_ks, Aad.ack().slice(), forged));
}

test "seq: sender counts from 1, receiver accepts only the very next number" {
    var tx: Seq = .{};
    var rx: Seq = .{};
    try t.expectEqual(@as(?u64, 1), tx.next());
    try t.expect(!rx.isNext(0));
    try t.expect(!rx.isNext(2));
    try t.expect(rx.isNext(1));
    // Not committed yet (the frame has not opened): 1 is still the one expected.
    try t.expect(rx.isNext(1));
    rx.commit();
    try t.expect(!rx.isNext(1)); // replay
    try t.expectEqual(@as(?u64, 2), tx.next());
    try t.expect(!rx.isNext(3)); // gap
    try t.expect(rx.isNext(2));
}

test "seq: a spent counter stops instead of wrapping" {
    var tx: Seq = .{ .last = max_seq - 1 };
    try t.expectEqual(@as(?u64, max_seq), tx.next());
    try t.expect(tx.next() == null);
    const rx: Seq = .{ .last = max_seq };
    try t.expect(!rx.isNext(max_seq + 1));
    try t.expect(!rx.isNext(0));
}

test "wipe clears a key" {
    var key = randomKey();
    wipe(&key);
    try t.expectEqualSlices(u8, &@as(Key, @splat(0)), &key);
}
