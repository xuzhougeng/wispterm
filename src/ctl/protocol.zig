//! JSON-lines wire protocol for the agent terminal control API (wisptermctl).
//! Pure: std-only, no GUI/socket deps, so both the in-process server and the
//! standalone client compile against it. One JSON object per line,
//! '\n'-terminated.
const std = @import("std");

pub const max_request_bytes = 64 * 1024;

/// `remotes` lists the devices this instance can control and the state of each
/// link. It is answered by the instance asked, never forwarded.
pub const Cmd = enum { panes, get_text, send_text, send_keys, ui_state, spawn, agent_state, spawn_result, run, close, job_status, label, events, session_start, session_end, remotes };

pub const Provider = enum { claude_code, codex };

/// Names one run of WispTerm: random, 16 hex digits. Surface ids and labels
/// mean something only within one.
pub const Instance = [16]u8;

pub fn validHexId(value: []const u8, length: usize) bool {
    if (value.len != length) return false;
    for (value) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

pub const Session = struct {
    provider: Provider,
    bytes: [128]u8 = @splat(0),
    len: u8,

    pub fn parse(kind: []const u8, id: []const u8) ?Session {
        const provider = std.meta.stringToEnum(Provider, kind) orelse return null;
        if (id.len == 0 or id.len > 128 or !std.ascii.isAlphanumeric(id[0])) return null;
        for (id) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return null;
        var session: Session = .{ .provider = provider, .len = @intCast(id.len) };
        @memcpy(session.bytes[0..id.len], id);
        return session;
    }

    pub fn idSlice(self: *const Session) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// Keep the namespace disjoint from WispTerm's 16-digit hexadecimal ids.
pub const Label = struct {
    bytes: [64]u8 = @splat(0),
    len: u8 = 0,

    pub fn parse(s: []const u8) ?Label {
        var result: Label = .{};
        if (s.len == 0 or s.len > result.bytes.len or !std.ascii.isAlphanumeric(s[0])) return null;
        var hex = s.len == 16;
        for (s) |b| {
            if (!std.ascii.isAlphanumeric(b) and b != '_' and b != '-' and b != '.') return null;
            if (!std.ascii.isHex(b)) hex = false;
        }
        if (hex) return null;
        result.len = @intCast(s.len);
        @memcpy(result.bytes[0..s.len], s);
        return result;
    }

    pub fn slice(self: *const Label) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub fn cmdToStr(c: Cmd) []const u8 {
    return switch (c) {
        .panes => "panes",
        .get_text => "get-text",
        .send_text => "send-text",
        .send_keys => "send-keys",
        .ui_state => "ui-state",
        .spawn => "spawn",
        .run => "run",
        .close => "close",
        .job_status => "job-status",
        .label => "label",
        .events => "events",
        .agent_state => "agent-state",
        .session_start => "session-start",
        .session_end => "session-end",
        .spawn_result => "spawn-result",
        .remotes => "remotes",
    };
}

pub fn cmdFromStr(s: []const u8) ?Cmd {
    inline for (@typeInfo(Cmd).@"enum".field_names) |f_name| {
        const c: Cmd = @field(Cmd, f_name);
        if (std.mem.eql(u8, s, cmdToStr(c))) return c;
    }
    return null;
}

/// What a remote controller may do. Loopback clients always hold `.write`;
/// a paired device is granted one of these (docs/agent-control.md,
/// "Control another device").
pub const Access = enum(u8) {
    read = 0,
    write = 1,

    pub fn label(self: Access) []const u8 {
        return switch (self) {
            .read => "read",
            .write => "write",
        };
    }

    pub fn parse(s: []const u8) ?Access {
        if (std.mem.eql(u8, s, "read")) return .read;
        if (std.mem.eql(u8, s, "write")) return .write;
        return null;
    }

    /// The lower of two grants (a per-device grant capped by the global one).
    pub fn min(a: Access, b: Access) Access {
        return if (@backingInt(a) <= @backingInt(b)) a else b;
    }

    pub fn permits(self: Access, cmd: Cmd) bool {
        return @backingInt(cmdAccess(cmd)) <= @backingInt(self);
    }
};

/// The access a command needs. Exhaustive on purpose: a new `Cmd` does not
/// compile until it is classified here.
pub fn cmdAccess(cmd: Cmd) Access {
    return switch (cmd) {
        .panes, .get_text, .ui_state, .agent_state, .spawn_result, .job_status, .events, .remotes => .read,
        .send_text, .send_keys, .spawn, .run, .close, .label, .session_start, .session_end => .write,
    };
}

/// Commands that mean something only on the machine they are run on, so they
/// are neither sent to a paired device nor taken from one: an event stream
/// holds its connection open, the session hooks speak for an agent in a pane
/// of this instance, and `remotes` is this instance's own list.
pub fn localOnly(cmd: Cmd) bool {
    return switch (cmd) {
        .events, .session_start, .session_end, .remotes => true,
        .panes, .get_text, .send_text, .send_keys, .ui_state, .spawn, .agent_state, .spawn_result, .run, .close, .job_status, .label => false,
    };
}

/// Where `spawn` puts the new terminal: a new tab, or a split of the active
/// tab's focused pane.
pub const SpawnSplit = enum {
    none,
    right,
    down,

    pub fn label(self: SpawnSplit) []const u8 {
        return switch (self) {
            .none => "",
            .right => "right",
            .down => "down",
        };
    }

    pub fn parse(s: []const u8) ?SpawnSplit {
        if (s.len == 0 or std.mem.eql(u8, s, "none")) return .none;
        if (std.mem.eql(u8, s, "right")) return .right;
        if (std.mem.eql(u8, s, "down") or std.mem.eql(u8, s, "below")) return .down;
        return null;
    }
};

pub const Request = struct {
    token: []const u8 = "",
    cmd: Cmd,
    id: []const u8 = "",
    launch_id: []const u8 = "",
    session_id: []const u8 = "",
    label: Label = .{},
    recent: ?u32 = null,
    data: []const u8 = "", // send-text input, or spawn's command line
    /// send-keys: key names in press order (`key_names.zig` grammar). The
    /// server encodes them with the surface's live key encoder.
    keys: []const []const u8 = &.{},
    cwd: []const u8 = "", // spawn working directory or SessionStart project directory
    /// spawn: agent kind label ("" = plain command); the UI seeds the new
    /// surface's agent identity with it.
    kind: []const u8 = "",
    split: SpawnSplit = .none,
    /// spawn / run: start the command again when WispTerm restores the pane
    /// after a restart.
    persist: bool = false,
    /// spawn-result: the ticket `spawn`, `run` or `close` returned.
    ticket: ?u32 = null,
    /// Name of a paired device to run the command on ("" = this instance).
    /// A server that cannot forward must refuse a request that names one: it
    /// must never run it locally instead.
    remote: []const u8 = "",

    // -- long waits (ctl-over-relay; a paired device holds the request) --
    /// agent-state / get-text: hold the request for up to this many
    /// milliseconds, answering as soon as the condition below holds. 0 = answer
    /// at once. Only a paired device holds a request; the loopback server
    /// answers at once whatever this says.
    wait_ms: u32 = 0,
    /// agent-state wait: the state labels to stop on.
    until: []const []const u8 = &.{},
    /// agent-state wait: stop only once this agent is the one identified
    /// ("" = whichever).
    app: []const u8 = "",
    /// get-text wait: the text to stop on, matched like `wait-for` does.
    pattern: []const u8 = "",
    /// get-text wait: `pattern` is a regex matched against each line.
    regex: bool = false,
    /// get-text wait: only the last N lines are searched.
    lines: ?u32 = null,

    /// Whether the request asks to be held until a condition is met.
    pub fn isWait(self: Request) bool {
        if (self.wait_ms == 0) return false;
        return switch (self.cmd) {
            .agent_state => self.until.len != 0,
            .get_text => self.pattern.len != 0,
            else => false,
        };
    }
};

/// The longest a request is held. Under the half minute after which proxies
/// drop a connection that carries nothing.
pub const max_wait_ms: u32 = 25_000;

/// States in one `until` list. There are fewer states than this.
pub const max_until: usize = 16;

/// Build one newline-terminated JSON request line. Caller owns the result.
pub fn encodeRequest(allocator: std.mem.Allocator, req: Request) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"token\":");
    try writeJsonString(allocator, &out, req.token);
    try out.appendSlice(allocator, ",\"cmd\":");
    try writeJsonString(allocator, &out, cmdToStr(req.cmd));
    if (req.id.len != 0) {
        try out.appendSlice(allocator, ",\"id\":");
        try writeJsonString(allocator, &out, req.id);
    }
    if (req.cmd == .session_start or req.cmd == .session_end) {
        try out.appendSlice(allocator, ",\"launchId\":");
        try writeJsonString(allocator, &out, req.launch_id);
        try out.appendSlice(allocator, ",\"sessionId\":");
        try writeJsonString(allocator, &out, req.session_id);
    }
    if (req.recent) |n| {
        try out.appendSlice(allocator, ",\"recent\":");
        try out.print(allocator, "{d}", .{n});
    }
    if (req.label.len > 0) {
        try out.appendSlice(allocator, ",\"label\":");
        try writeJsonString(allocator, &out, req.label.slice());
    }
    if (req.cmd == .send_text or req.cmd == .spawn or req.cmd == .run) {
        try out.appendSlice(allocator, ",\"data\":");
        try writeJsonString(allocator, &out, req.data);
    }
    if (req.cmd == .send_keys) {
        try out.appendSlice(allocator, ",\"keys\":[");
        for (req.keys, 0..) |k, i| {
            if (i != 0) try out.append(allocator, ',');
            try writeJsonString(allocator, &out, k);
        }
        try out.append(allocator, ']');
    }
    if (req.cwd.len != 0) {
        try out.appendSlice(allocator, ",\"cwd\":");
        try writeJsonString(allocator, &out, req.cwd);
    }
    if (req.kind.len != 0) {
        try out.appendSlice(allocator, ",\"kind\":");
        try writeJsonString(allocator, &out, req.kind);
    }
    if (req.split != .none) {
        try out.appendSlice(allocator, ",\"split\":");
        try writeJsonString(allocator, &out, req.split.label());
    }
    if (req.persist) try out.appendSlice(allocator, ",\"persist\":true");
    if (req.ticket) |n| {
        try out.appendSlice(allocator, ",\"ticket\":");
        try out.print(allocator, "{d}", .{n});
    }
    if (req.remote.len != 0) {
        try out.appendSlice(allocator, ",\"remote\":");
        try writeJsonString(allocator, &out, req.remote);
    }
    if (req.wait_ms != 0) try out.print(allocator, ",\"waitMs\":{d}", .{req.wait_ms});
    if (req.until.len != 0) {
        try out.appendSlice(allocator, ",\"until\":[");
        for (req.until, 0..) |state, i| {
            if (i != 0) try out.append(allocator, ',');
            try writeJsonString(allocator, &out, state);
        }
        try out.append(allocator, ']');
    }
    if (req.app.len != 0) {
        try out.appendSlice(allocator, ",\"app\":");
        try writeJsonString(allocator, &out, req.app);
    }
    if (req.pattern.len != 0) {
        try out.appendSlice(allocator, ",\"pattern\":");
        try writeJsonString(allocator, &out, req.pattern);
    }
    if (req.regex) try out.appendSlice(allocator, ",\"regex\":true");
    if (req.lines) |n| try out.print(allocator, ",\"lines\":{d}", .{n});
    try out.appendSlice(allocator, "}\n");
    return out.toOwnedSlice(allocator);
}

/// Parsed request; owns the JSON arena that backs the borrowed slices.
pub const ParsedRequest = struct {
    parsed: std.json.Parsed(std.json.Value),
    value: Request,
    pub fn deinit(self: *ParsedRequest) void {
        self.parsed.deinit();
    }
};

/// Parse one request line. Errors on malformed JSON or unknown/absent cmd.
/// `.alloc_always` keeps parsed strings independent of `line` (the caller may
/// free or reuse the source buffer immediately after).
pub fn parseRequest(allocator: std.mem.Allocator, line: []const u8) !ParsedRequest {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    if (parsed.value != .object) return error.InvalidRequest;
    const obj = parsed.value.object;

    const cmd_str = stringField(obj, "cmd") orelse return error.InvalidRequest;
    const cmd = cmdFromStr(cmd_str) orelse return error.UnknownCommand;
    var req = Request{ .cmd = cmd };
    req.token = stringField(obj, "token") orelse "";
    req.id = stringField(obj, "id") orelse "";
    req.launch_id = stringField(obj, "launchId") orelse "";
    req.session_id = stringField(obj, "sessionId") orelse "";
    req.data = stringField(obj, "data") orelse "";
    req.cwd = stringField(obj, "cwd") orelse "";
    req.kind = stringField(obj, "kind") orelse "";
    req.remote = stringField(obj, "remote") orelse "";
    if (obj.get("label")) |value| {
        if (value != .string) return error.InvalidRequest;
        req.label = Label.parse(value.string) orelse return error.InvalidRequest;
    }
    if (stringField(obj, "split")) |s| req.split = SpawnSplit.parse(s) orelse return error.InvalidRequest;
    if (obj.get("persist")) |v| req.persist = v == .bool and v.bool;
    if (obj.get("keys")) |v| {
        if (v != .array) return error.InvalidRequest;
        // Backed by the parsed arena, freed with the ParsedRequest.
        const keys = try parsed.arena.allocator().alloc([]const u8, v.array.items.len);
        for (v.array.items, 0..) |item, i| {
            if (item != .string) return error.InvalidRequest;
            keys[i] = item.string;
        }
        req.keys = keys;
    }
    if (obj.get("recent")) |v| {
        // Clamp to u32 range: a huge value must not panic (@intCast) the server
        // thread — and parseRequest runs BEFORE token auth, so this is reachable
        // pre-auth by any local client.
        if (v == .integer and v.integer >= 0)
            req.recent = @intCast(@min(v.integer, @as(i64, std.math.maxInt(u32))));
    }
    if (obj.get("ticket")) |v| {
        if (v == .integer and v.integer >= 0)
            req.ticket = @intCast(@min(v.integer, @as(i64, std.math.maxInt(u32))));
    }
    if (obj.get("waitMs")) |v| {
        // Capped here, so nothing downstream can be made to hold a request
        // for longer whatever the line says.
        if (v == .integer and v.integer >= 0)
            req.wait_ms = @intCast(@min(v.integer, @as(i64, max_wait_ms)));
    }
    if (obj.get("until")) |v| {
        if (v != .array or v.array.items.len > max_until) return error.InvalidRequest;
        const until = try parsed.arena.allocator().alloc([]const u8, v.array.items.len);
        for (v.array.items, 0..) |item, i| {
            if (item != .string) return error.InvalidRequest;
            until[i] = item.string;
        }
        req.until = until;
    }
    req.app = stringField(obj, "app") orelse "";
    req.pattern = stringField(obj, "pattern") orelse "";
    if (obj.get("regex")) |v| req.regex = v == .bool and v.bool;
    if (obj.get("lines")) |v| {
        if (v == .integer and v.integer >= 0)
            req.lines = @intCast(@min(v.integer, @as(i64, std.math.maxInt(u32))));
    }
    return .{ .parsed = parsed, .value = req };
}

/// How long the request in `line` asks to be held (0 for one that does not,
/// or that cannot be read). For a transport that has to wait that much longer
/// for the answer.
pub fn requestHoldMs(allocator: std.mem.Allocator, line: []const u8) u32 {
    var parsed = parseRequest(allocator, line) catch return 0;
    defer parsed.deinit();
    return if (parsed.value.isWait()) parsed.value.wait_ms else 0;
}

fn stringField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

// --- server response builders (newline-terminated; caller owns) ---

pub fn encodeOk(allocator: std.mem.Allocator) ![]u8 {
    return allocator.dupe(u8, "{\"ok\":true}\n");
}

pub fn encodeOkText(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"ok\":true,\"result\":");
    try writeJsonString(allocator, &out, text);
    try out.appendSlice(allocator, "}\n");
    return out.toOwnedSlice(allocator);
}

/// `raw` must already be valid JSON (e.g. the panes object). Embedded verbatim.
pub fn encodeOkRawJson(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"ok\":true,\"result\":");
    try out.appendSlice(allocator, raw);
    try out.appendSlice(allocator, "}\n");
    return out.toOwnedSlice(allocator);
}

/// The answer to a held `get-text`: the text as it is now, and whether it is
/// what was waited for.
pub fn encodeOkTextMatched(allocator: std.mem.Allocator, text: []const u8, matched: bool) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"ok\":true,\"result\":");
    try writeJsonString(allocator, &out, text);
    try out.print(allocator, ",\"matched\":{}}}\n", .{matched});
    return out.toOwnedSlice(allocator);
}

/// The answer to a held `agent-state`. `raw` must already be valid JSON.
pub fn encodeOkRawJsonMatched(allocator: std.mem.Allocator, raw: []const u8, matched: bool) ![]u8 {
    return std.fmt.allocPrint(allocator, "{{\"ok\":true,\"result\":{s},\"matched\":{}}}\n", .{ raw, matched });
}

pub fn encodeError(allocator: std.mem.Allocator, msg: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"ok\":false,\"error\":");
    try writeJsonString(allocator, &out, msg);
    try out.appendSlice(allocator, "}\n");
    return out.toOwnedSlice(allocator);
}

/// Machine-readable kind of a failed request, for the few a client treats
/// differently (`wisptermctl` exits 2 on a timeout, 1 on any other failure).
pub const ErrorCode = enum {
    /// No answer came in time. The command may or may not have run.
    timeout,

    pub fn label(self: ErrorCode) []const u8 {
        return switch (self) {
            .timeout => "timeout",
        };
    }

    pub fn parse(s: []const u8) ?ErrorCode {
        if (std.mem.eql(u8, s, "timeout")) return .timeout;
        return null;
    }
};

/// An error reply that also names its kind (`"code"`).
pub fn encodeErrorCode(allocator: std.mem.Allocator, msg: []const u8, code: ErrorCode) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"ok\":false,\"error\":");
    try writeJsonString(allocator, &out, msg);
    try out.print(allocator, ",\"code\":\"{s}\"}}\n", .{code.label()});
    return out.toOwnedSlice(allocator);
}

// --- client response parsing ---

pub const Response = struct {
    parsed: std.json.Parsed(std.json.Value),
    ok: bool,
    error_msg: []const u8 = "", // borrows the arena
    /// The reply's `code`, when it has one this build knows.
    error_code: ?ErrorCode = null,
    /// result decoded as a JSON string (get-text), else null. Borrows arena.
    result_text: ?[]const u8 = null,
    /// raw JSON text of `result` (panes object), or "" when absent. Borrows arena.
    result_raw: []const u8 = "",
    /// A held request's verdict: whether what was waited for was seen. Null
    /// when the request was not held (not asked to, or answered by something
    /// that does not hold requests).
    matched: ?bool = null,
    pub fn deinit(self: *Response) void {
        self.parsed.deinit();
    }
};

pub fn parseResponse(allocator: std.mem.Allocator, line: []const u8) !Response {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, line, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    if (parsed.value != .object) return error.InvalidResponse;
    const obj = parsed.value.object;
    const ok = if (obj.get("ok")) |v| (v == .bool and v.bool) else false;
    var resp = Response{ .parsed = parsed, .ok = ok };
    resp.error_msg = stringField(obj, "error") orelse "";
    if (stringField(obj, "code")) |code| resp.error_code = ErrorCode.parse(code);
    if (obj.get("matched")) |v| {
        if (v == .bool) resp.matched = v.bool;
    }
    if (obj.get("result")) |v| {
        if (v == .string) {
            resp.result_text = v.string;
        } else {
            // Re-stringify non-string results (the panes object) for passthrough,
            // into the parsed arena so it is freed with the Response.
            resp.result_raw = try std.json.Stringify.valueAlloc(parsed.arena.allocator(), v, .{});
        }
    }
    return resp;
}

/// Minimal JSON string writer reusing the stdlib escaper.
fn writeJsonString(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), s: []const u8) !void {
    const encoded = try std.json.Stringify.valueAlloc(allocator, std.json.Value{ .string = s }, .{});
    defer allocator.free(encoded);
    try out.appendSlice(allocator, encoded);
}

// ---- tests ----
const t = std.testing;

test "request round-trips token/cmd/id/recent" {
    const line = try encodeRequest(t.allocator, .{ .token = "abc", .cmd = .get_text, .id = "surf01", .recent = 50 });
    defer t.allocator.free(line);
    try t.expect(line[line.len - 1] == '\n');
    var pr = try parseRequest(t.allocator, line);
    defer pr.deinit();
    try t.expectEqualStrings("abc", pr.value.token);
    try t.expectEqual(Cmd.get_text, pr.value.cmd);
    try t.expectEqualStrings("surf01", pr.value.id);
    try t.expectEqual(@as(?u32, 50), pr.value.recent);
}

test "send-text data with newline survives JSON round-trip" {
    const line = try encodeRequest(t.allocator, .{ .token = "x", .cmd = .send_text, .id = "s", .data = "ls -la\n" });
    defer t.allocator.free(line);
    var pr = try parseRequest(t.allocator, line);
    defer pr.deinit();
    try t.expectEqualStrings("ls -la\n", pr.value.data);
}

test "parseRequest clamps an out-of-u32 recent instead of panicking" {
    var pr = try parseRequest(t.allocator, "{\"token\":\"x\",\"cmd\":\"get-text\",\"id\":\"s\",\"recent\":5000000000}");
    defer pr.deinit();
    try t.expectEqual(@as(?u32, std.math.maxInt(u32)), pr.value.recent);
}

test "spawn round-trips command + cwd" {
    const line = try encodeRequest(t.allocator, .{ .token = "x", .cmd = .spawn, .data = "claude -r abc", .cwd = "F:\\proj" });
    defer t.allocator.free(line);
    var pr = try parseRequest(t.allocator, line);
    defer pr.deinit();
    try t.expectEqual(Cmd.spawn, pr.value.cmd);
    try t.expectEqualStrings("claude -r abc", pr.value.data);
    try t.expectEqualStrings("F:\\proj", pr.value.cwd);
}

test "spawn with empty cwd omits the field" {
    const line = try encodeRequest(t.allocator, .{ .token = "x", .cmd = .spawn, .data = "bash" });
    defer t.allocator.free(line);
    try t.expect(std.mem.indexOf(u8, line, "cwd") == null);
    try t.expect(std.mem.indexOf(u8, line, "persist") == null);
    var pr = try parseRequest(t.allocator, line);
    defer pr.deinit();
    try t.expectEqualStrings("", pr.value.cwd);
    try t.expect(!pr.value.persist);
}

test "run round-trips persist" {
    const line = try encodeRequest(t.allocator, .{ .token = "x", .cmd = .run, .data = "make", .persist = true });
    defer t.allocator.free(line);
    var pr = try parseRequest(t.allocator, line);
    defer pr.deinit();
    try t.expect(pr.value.persist);
}

test "spawn round-trips kind + split; spawn-result carries its ticket" {
    const line = try encodeRequest(t.allocator, .{ .token = "x", .cmd = .spawn, .data = "codex -m gpt", .kind = "codex", .split = .right });
    defer t.allocator.free(line);
    var pr = try parseRequest(t.allocator, line);
    defer pr.deinit();
    try t.expectEqualStrings("codex", pr.value.kind);
    try t.expectEqual(SpawnSplit.right, pr.value.split);

    const plain = try encodeRequest(t.allocator, .{ .token = "x", .cmd = .spawn, .data = "bash" });
    defer t.allocator.free(plain);
    try t.expect(std.mem.indexOf(u8, plain, "kind") == null);
    try t.expect(std.mem.indexOf(u8, plain, "split") == null);

    const res = try encodeRequest(t.allocator, .{ .token = "x", .cmd = .spawn_result, .ticket = 7 });
    defer t.allocator.free(res);
    var rr = try parseRequest(t.allocator, res);
    defer rr.deinit();
    try t.expectEqual(Cmd.spawn_result, rr.value.cmd);
    try t.expectEqual(@as(?u32, 7), rr.value.ticket);

    try t.expectError(error.InvalidRequest, parseRequest(t.allocator, "{\"cmd\":\"spawn\",\"split\":\"sideways\"}"));
}

test "send-keys carries its key list and rejects a malformed one" {
    try t.expectEqual(Cmd.send_keys, cmdFromStr("send-keys").?);
    const line = try encodeRequest(t.allocator, .{ .token = "tok", .cmd = .send_keys, .id = "s1", .keys = &.{ "esc", "ctrl+c", "\"q\"" } });
    defer t.allocator.free(line);
    try t.expect(std.mem.indexOf(u8, line, "\"keys\":[\"esc\",\"ctrl+c\",\"\\\"q\\\"\"]") != null);
    var pr = try parseRequest(t.allocator, line);
    defer pr.deinit();
    try t.expectEqual(Cmd.send_keys, pr.value.cmd);
    try t.expectEqualStrings("s1", pr.value.id);
    try t.expectEqual(@as(usize, 3), pr.value.keys.len);
    try t.expectEqualStrings("ctrl+c", pr.value.keys[1]);
    try t.expectEqualStrings("\"q\"", pr.value.keys[2]);

    // Other commands never emit the field, and a non-array / non-string
    // list is a malformed request.
    const text = try encodeRequest(t.allocator, .{ .token = "tok", .cmd = .send_text, .id = "s1", .data = "x" });
    defer t.allocator.free(text);
    try t.expect(std.mem.indexOf(u8, text, "keys") == null);
    try t.expectError(error.InvalidRequest, parseRequest(t.allocator, "{\"cmd\":\"send-keys\",\"keys\":\"esc\"}"));
    try t.expectError(error.InvalidRequest, parseRequest(t.allocator, "{\"cmd\":\"send-keys\",\"keys\":[1]}"));
    var empty = try parseRequest(t.allocator, "{\"cmd\":\"send-keys\",\"id\":\"s1\"}");
    defer empty.deinit();
    try t.expectEqual(@as(usize, 0), empty.value.keys.len);
}

test "agent-state command round-trips" {
    try t.expectEqual(Cmd.agent_state, cmdFromStr("agent-state").?);
    const line = try encodeRequest(t.allocator, .{ .token = "tok", .cmd = .agent_state, .id = "s1" });
    defer t.allocator.free(line);
    var pr = try parseRequest(t.allocator, line);
    defer pr.deinit();
    try t.expectEqual(Cmd.agent_state, pr.value.cmd);
    try t.expectEqualStrings("s1", pr.value.id);
}

test "ui-state command round-trips through cmd<->str and encode/parse" {
    try t.expectEqual(Cmd.ui_state, cmdFromStr("ui-state").?);
    try t.expectEqualStrings("ui-state", cmdToStr(.ui_state));
    const line = try encodeRequest(t.allocator, .{ .token = "tok", .cmd = .ui_state });
    defer t.allocator.free(line);
    var pr = try parseRequest(t.allocator, line);
    defer pr.deinit();
    try t.expectEqual(Cmd.ui_state, pr.value.cmd);
}

test "parseRequest rejects unknown command and non-object" {
    try t.expectError(error.UnknownCommand, parseRequest(t.allocator, "{\"cmd\":\"nope\"}"));
    try t.expectError(error.InvalidRequest, parseRequest(t.allocator, "[]"));
    try t.expectError(error.InvalidRequest, parseRequest(t.allocator, "{\"token\":\"x\"}"));
}

test "ok-text response round-trips terminal text with control + CJK chars" {
    const line = try encodeOkText(t.allocator, "line1\r\n\"quoted\"\t你好");
    defer t.allocator.free(line);
    var r = try parseResponse(t.allocator, line);
    defer r.deinit();
    try t.expect(r.ok);
    try t.expectEqualStrings("line1\r\n\"quoted\"\t你好", r.result_text.?);
}

test "ok-raw-json response exposes result_raw, error response carries message" {
    const ok = try encodeOkRawJson(t.allocator, "{\"activeTab\":0,\"tabs\":[]}");
    defer t.allocator.free(ok);
    var r = try parseResponse(t.allocator, ok);
    defer r.deinit();
    try t.expect(r.ok);
    try t.expect(r.result_raw.len > 0);
    try t.expect(std.mem.indexOf(u8, r.result_raw, "activeTab") != null);

    const err = try encodeError(t.allocator, "unauthorized");
    defer t.allocator.free(err);
    var re = try parseResponse(t.allocator, err);
    defer re.deinit();
    try t.expect(!re.ok);
    try t.expectEqualStrings("unauthorized", re.error_msg);
}

test "encodeOk is a bare success line" {
    const line = try encodeOk(t.allocator);
    defer t.allocator.free(line);
    var r = try parseResponse(t.allocator, line);
    defer r.deinit();
    try t.expect(r.ok);
    try t.expect(r.result_text == null);
    try t.expectEqualStrings("", r.result_raw);
}

test "remote names the target device and is omitted for a local request" {
    const line = try encodeRequest(t.allocator, .{ .token = "tok", .cmd = .panes, .remote = "ws-a" });
    defer t.allocator.free(line);
    var pr = try parseRequest(t.allocator, line);
    defer pr.deinit();
    try t.expectEqualStrings("ws-a", pr.value.remote);

    const local = try encodeRequest(t.allocator, .{ .token = "tok", .cmd = .panes });
    defer t.allocator.free(local);
    try t.expect(std.mem.indexOf(u8, local, "remote") == null);
    var lr = try parseRequest(t.allocator, local);
    defer lr.deinit();
    try t.expectEqualStrings("", lr.value.remote);
}

test "access: read covers the observing commands, write covers everything" {
    const reads = [_]Cmd{ .panes, .get_text, .ui_state, .agent_state, .spawn_result, .job_status, .events, .remotes };
    const writes = [_]Cmd{ .send_text, .send_keys, .spawn, .run, .close, .label, .session_start, .session_end };
    for (reads) |c| {
        try t.expect(Access.read.permits(c));
        try t.expect(Access.write.permits(c));
    }
    for (writes) |c| {
        try t.expect(!Access.read.permits(c));
        try t.expect(Access.write.permits(c));
    }
    // Every command is classified (no Cmd falls outside the two lists).
    try t.expectEqual(@typeInfo(Cmd).@"enum".field_names.len, reads.len + writes.len);
}

test "access: parse/label round-trip and min picks the lower grant" {
    try t.expectEqual(Access.read, Access.parse("read").?);
    try t.expectEqual(Access.write, Access.parse(Access.write.label()).?);
    try t.expect(Access.parse("admin") == null);
    try t.expect(Access.parse("") == null);
    try t.expectEqual(Access.read, Access.min(.write, .read));
    try t.expectEqual(Access.read, Access.min(.read, .write));
    try t.expectEqual(Access.write, Access.min(.write, .write));
}

test "remotes is a read command with a wire name of its own" {
    try t.expectEqual(Cmd.remotes, cmdFromStr("remotes").?);
    try t.expectEqual(Access.read, cmdAccess(.remotes));

    const line = try encodeRequest(t.allocator, .{ .token = "x", .cmd = .remotes });
    defer t.allocator.free(line);
    var pr = try parseRequest(t.allocator, line);
    defer pr.deinit();
    try t.expectEqual(Cmd.remotes, pr.value.cmd);
}

test "an error reply can name its kind, and an unknown kind is not an error" {
    const line = try encodeErrorCode(t.allocator, "timed out waiting for the device", .timeout);
    defer t.allocator.free(line);
    try t.expect(line[line.len - 1] == '\n');
    var resp = try parseResponse(t.allocator, line);
    defer resp.deinit();
    try t.expect(!resp.ok);
    try t.expectEqualStrings("timed out waiting for the device", resp.error_msg);
    try t.expectEqual(@as(?ErrorCode, .timeout), resp.error_code);

    // A plain error, and one with a code from a newer server.
    var plain = try parseResponse(t.allocator, "{\"ok\":false,\"error\":\"surface not found\"}");
    defer plain.deinit();
    try t.expectEqual(@as(?ErrorCode, null), plain.error_code);
    var newer = try parseResponse(t.allocator, "{\"ok\":false,\"error\":\"x\",\"code\":\"quota\"}");
    defer newer.deinit();
    try t.expectEqual(@as(?ErrorCode, null), newer.error_code);
    try t.expectEqualStrings("x", newer.error_msg);
}

test "a wait round-trips its time and condition, and is left out of a plain request" {
    const agent = try encodeRequest(t.allocator, .{
        .cmd = .agent_state,
        .id = "s1",
        .wait_ms = 5000,
        .until = &.{ "idle", "done" },
        .app = "codex",
    });
    defer t.allocator.free(agent);
    var pa = try parseRequest(t.allocator, agent);
    defer pa.deinit();
    try t.expectEqual(@as(u32, 5000), pa.value.wait_ms);
    try t.expectEqual(@as(usize, 2), pa.value.until.len);
    try t.expectEqualStrings("idle", pa.value.until[0]);
    try t.expectEqualStrings("done", pa.value.until[1]);
    try t.expectEqualStrings("codex", pa.value.app);
    try t.expect(pa.value.isWait());

    const text = try encodeRequest(t.allocator, .{
        .cmd = .get_text,
        .id = "s1",
        .wait_ms = 25_000,
        .pattern = "\\$ $",
        .regex = true,
        .lines = 3,
    });
    defer t.allocator.free(text);
    var pt = try parseRequest(t.allocator, text);
    defer pt.deinit();
    try t.expectEqual(@as(u32, 25_000), pt.value.wait_ms);
    try t.expectEqualStrings("\\$ $", pt.value.pattern);
    try t.expect(pt.value.regex);
    try t.expectEqual(@as(?u32, 3), pt.value.lines);
    try t.expect(pt.value.isWait());

    const plain = try encodeRequest(t.allocator, .{ .cmd = .get_text, .id = "s1" });
    defer t.allocator.free(plain);
    for ([_][]const u8{ "waitMs", "until", "app", "pattern", "regex", "lines" }) |field| {
        try t.expect(std.mem.indexOf(u8, plain, field) == null);
    }
    var pp = try parseRequest(t.allocator, plain);
    defer pp.deinit();
    try t.expect(!pp.value.isWait());
    try t.expectEqual(@as(u32, 0), pp.value.wait_ms);
    try t.expectEqual(@as(?u32, null), pp.value.lines);
    try t.expect(!pp.value.regex);
}

test "waitMs is capped at the longest hold, and what is not a number is no wait" {
    var long = try parseRequest(t.allocator, "{\"cmd\":\"agent-state\",\"id\":\"s\",\"waitMs\":25001,\"until\":[\"idle\"]}");
    defer long.deinit();
    try t.expectEqual(max_wait_ms, long.value.wait_ms);
    var huge = try parseRequest(t.allocator, "{\"cmd\":\"agent-state\",\"id\":\"s\",\"waitMs\":9000000000000,\"until\":[\"idle\"]}");
    defer huge.deinit();
    try t.expectEqual(max_wait_ms, huge.value.wait_ms);
    var exact = try parseRequest(t.allocator, "{\"cmd\":\"agent-state\",\"id\":\"s\",\"waitMs\":25000,\"until\":[\"idle\"]}");
    defer exact.deinit();
    try t.expectEqual(@as(u32, 25_000), exact.value.wait_ms);

    for ([_][]const u8{
        "{\"cmd\":\"agent-state\",\"id\":\"s\",\"waitMs\":-5,\"until\":[\"idle\"]}",
        "{\"cmd\":\"agent-state\",\"id\":\"s\",\"waitMs\":\"5000\",\"until\":[\"idle\"]}",
        "{\"cmd\":\"agent-state\",\"id\":\"s\",\"waitMs\":1.5,\"until\":[\"idle\"]}",
    }) |line| {
        var parsed = try parseRequest(t.allocator, line);
        defer parsed.deinit();
        try t.expectEqual(@as(u32, 0), parsed.value.wait_ms);
        try t.expect(!parsed.value.isWait());
    }

    // An out-of-range `lines` must not panic either: this runs before auth.
    var lines = try parseRequest(t.allocator, "{\"cmd\":\"get-text\",\"id\":\"s\",\"lines\":5000000000}");
    defer lines.deinit();
    try t.expectEqual(@as(?u32, std.math.maxInt(u32)), lines.value.lines);
}

test "a wait needs a time, a condition and a command that can be waited on" {
    const no_time: Request = .{ .cmd = .agent_state, .id = "s", .until = &.{"idle"} };
    try t.expect(!no_time.isWait());
    const no_states: Request = .{ .cmd = .agent_state, .id = "s", .wait_ms = 1000, .app = "codex" };
    try t.expect(!no_states.isWait());
    const no_pattern: Request = .{ .cmd = .get_text, .id = "s", .wait_ms = 1000, .regex = true };
    try t.expect(!no_pattern.isWait());
    // The condition of the other command does not count.
    const crossed: Request = .{ .cmd = .get_text, .id = "s", .wait_ms = 1000, .until = &.{"idle"} };
    try t.expect(!crossed.isWait());
    // Nothing else is ever held, least of all a command that types.
    const typing: Request = .{ .cmd = .send_text, .id = "s", .data = "x", .wait_ms = 1000, .until = &.{"idle"}, .pattern = "x" };
    try t.expect(!typing.isWait());
    const panes: Request = .{ .cmd = .panes, .wait_ms = 1000, .until = &.{"idle"}, .pattern = "x" };
    try t.expect(!panes.isWait());
}

test "a malformed until list is a malformed request" {
    try t.expectError(error.InvalidRequest, parseRequest(t.allocator, "{\"cmd\":\"agent-state\",\"until\":\"idle\"}"));
    try t.expectError(error.InvalidRequest, parseRequest(t.allocator, "{\"cmd\":\"agent-state\",\"until\":[1]}"));
    var line: std.ArrayListUnmanaged(u8) = .empty;
    defer line.deinit(t.allocator);
    for ([_]usize{ max_until + 1, max_until }) |count| {
        line.clearRetainingCapacity();
        try line.appendSlice(t.allocator, "{\"cmd\":\"agent-state\",\"until\":[");
        for (0..count) |i| {
            if (i != 0) try line.append(t.allocator, ',');
            try line.appendSlice(t.allocator, "\"idle\"");
        }
        try line.appendSlice(t.allocator, "]}");
        if (count > max_until) try t.expectError(error.InvalidRequest, parseRequest(t.allocator, line.items));
    }
    var parsed = try parseRequest(t.allocator, line.items);
    defer parsed.deinit();
    try t.expectEqual(max_until, parsed.value.until.len);
}

test "requestHoldMs reads how long a line asks to be held" {
    const held = try encodeRequest(t.allocator, .{ .cmd = .get_text, .id = "s", .wait_ms = 4000, .pattern = "done" });
    defer t.allocator.free(held);
    try t.expectEqual(@as(u32, 4000), requestHoldMs(t.allocator, held));

    const plain = try encodeRequest(t.allocator, .{ .cmd = .get_text, .id = "s" });
    defer t.allocator.free(plain);
    try t.expectEqual(@as(u32, 0), requestHoldMs(t.allocator, plain));

    // A time without a condition is not a hold, nor is a line that is no request.
    const idle = try encodeRequest(t.allocator, .{ .cmd = .get_text, .id = "s", .wait_ms = 4000 });
    defer t.allocator.free(idle);
    try t.expectEqual(@as(u32, 0), requestHoldMs(t.allocator, idle));
    try t.expectEqual(@as(u32, 0), requestHoldMs(t.allocator, "not json"));
}

test "a held request's answer says whether it matched; a plain answer says nothing" {
    const text = try encodeOkTextMatched(t.allocator, "line \"1\"\n$ ", true);
    defer t.allocator.free(text);
    try t.expect(text[text.len - 1] == '\n');
    var rt = try parseResponse(t.allocator, text);
    defer rt.deinit();
    try t.expect(rt.ok);
    try t.expectEqualStrings("line \"1\"\n$ ", rt.result_text.?);
    try t.expectEqual(@as(?bool, true), rt.matched);

    const json = try encodeOkRawJsonMatched(t.allocator, "{\"agentState\":\"running\"}", false);
    defer t.allocator.free(json);
    try t.expect(json[json.len - 1] == '\n');
    var rj = try parseResponse(t.allocator, json);
    defer rj.deinit();
    try t.expect(rj.ok);
    try t.expect(std.mem.indexOf(u8, rj.result_raw, "running") != null);
    try t.expectEqual(@as(?bool, false), rj.matched);

    const plain = try encodeOkText(t.allocator, "screen");
    defer t.allocator.free(plain);
    var rp = try parseResponse(t.allocator, plain);
    defer rp.deinit();
    try t.expectEqual(@as(?bool, null), rp.matched);
    var odd = try parseResponse(t.allocator, "{\"ok\":true,\"result\":\"x\",\"matched\":\"yes\"}");
    defer odd.deinit();
    try t.expectEqual(@as(?bool, null), odd.matched);
}
