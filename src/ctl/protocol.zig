//! JSON-lines wire protocol for the agent terminal control API (wisptermctl).
//! Pure: std-only, no GUI/socket deps, so both the in-process server and the
//! standalone client compile against it. One JSON object per line,
//! '\n'-terminated.
const std = @import("std");

pub const max_request_bytes = 64 * 1024;

pub const Cmd = enum { panes, get_text, send_text, send_keys, ui_state, spawn, agent_state, spawn_result, run, job_status, label, events, session_start, session_end };

pub const Provider = enum { claude_code, codex };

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
        .job_status => "job-status",
        .label => "label",
        .events => "events",
        .agent_state => "agent-state",
        .session_start => "session-start",
        .session_end => "session-end",
        .spawn_result => "spawn-result",
    };
}

pub fn cmdFromStr(s: []const u8) ?Cmd {
    inline for (@typeInfo(Cmd).@"enum".field_names) |f_name| {
        const c: Cmd = @field(Cmd, f_name);
        if (std.mem.eql(u8, s, cmdToStr(c))) return c;
    }
    return null;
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
    /// spawn-result: the ticket `spawn` returned.
    ticket: ?u32 = null,
};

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
    if (req.ticket) |n| {
        try out.appendSlice(allocator, ",\"ticket\":");
        try out.print(allocator, "{d}", .{n});
    }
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
    if (obj.get("label")) |value| {
        if (value != .string) return error.InvalidRequest;
        req.label = Label.parse(value.string) orelse return error.InvalidRequest;
    }
    if (stringField(obj, "split")) |s| req.split = SpawnSplit.parse(s) orelse return error.InvalidRequest;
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
    return .{ .parsed = parsed, .value = req };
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

pub fn encodeError(allocator: std.mem.Allocator, msg: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"ok\":false,\"error\":");
    try writeJsonString(allocator, &out, msg);
    try out.appendSlice(allocator, "}\n");
    return out.toOwnedSlice(allocator);
}

// --- client response parsing ---

pub const Response = struct {
    parsed: std.json.Parsed(std.json.Value),
    ok: bool,
    error_msg: []const u8 = "", // borrows the arena
    /// result decoded as a JSON string (get-text), else null. Borrows arena.
    result_text: ?[]const u8 = null,
    /// raw JSON text of `result` (panes object), or "" when absent. Borrows arena.
    result_raw: []const u8 = "",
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
    var pr = try parseRequest(t.allocator, line);
    defer pr.deinit();
    try t.expectEqualStrings("", pr.value.cwd);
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
