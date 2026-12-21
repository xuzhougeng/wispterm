//! MiniMax Code (`mcode`) session provider. MiniMax Code stores each session
//! under `~/.minimax/v2/sessions/YYYY/MM/DD/<timestamp>-session_<base64url>/`
//! with `messages.jsonl`, optional `manifest.json` (sessionId, createdAtMs,
//! updatedAtMs), and optional `llm-call.json` (systemPrompt containing
//! `- Primary working directory: <path>`).
//! Parsing is fail-soft like the other providers: malformed lines are skipped
//! and only OutOfMemory propagates.

const std = @import("std");
const types = @import("types.zig");

pub const ParseError = error{OutOfMemory};

/// How much of llm-call.json the scanners read. The runtime writes it as
/// canonical JSON (keys sorted), so `systemPrompt` precedes the tool schemas
/// that make up most of its size (up to 4 MiB); the working-directory line
/// sits in the prompt's Environment section, about 15 KiB in.
pub const LLM_CALL_PREFIX_BYTES: usize = 256 * 1024;

pub fn parseMetadata(
    allocator: std.mem.Allocator,
    source_path: []const u8,
    messages_jsonl: []const u8,
    manifest_json: []const u8,
    llm_call_json: []const u8,
) ParseError!types.SessionMeta {
    var meta = try initMetadata(allocator, source_path);
    errdefer freeMetadata(allocator, meta);

    try parseManifestMetadata(allocator, manifest_json, &meta);
    if (meta.session_id.len == 0) {
        const fallback_id = try sessionIdFromPath(allocator, source_path);
        defer allocator.free(fallback_id);
        try replaceOwned(allocator, &meta.session_id, fallback_id);
    }
    try parseLlmCallProjectDir(allocator, llm_call_json, &meta);
    try parseMessagesMetadata(allocator, messages_jsonl, &meta);

    if (meta.title.len == 0) try replaceOwned(allocator, &meta.title, meta.session_id);
    if (meta.summary.len == 0) try replaceOwned(allocator, &meta.summary, meta.title);
    return meta;
}

pub fn parseTranscript(
    allocator: std.mem.Allocator,
    messages_jsonl: []const u8,
) ParseError![]types.TranscriptMessage {
    var messages: std.ArrayListUnmanaged(types.TranscriptMessage) = .empty;
    errdefer {
        freeTranscriptList(allocator, messages.items);
        messages.deinit(allocator);
    }

    var lines = std.mem.splitScalar(u8, messages_jsonl, '\n');
    while (lines.next()) |line| {
        var parsed = (try parseLine(allocator, line)) orelse continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;

        const message = objectObject(parsed.value.object, "message") orelse continue;
        const role_name = objectString(message, "role") orelse continue;
        const timestamp_ms = objectInt(message, "timestamp");

        if (std.mem.eql(u8, role_name, "user")) {
            const content = message.get("content") orelse continue;
            const text = (try ownedUserText(allocator, content, message)) orelse continue;
            errdefer allocator.free(text);
            try messages.append(allocator, .{
                .role = .user,
                .kind = .normal,
                .content = text,
                .timestamp_ms = timestamp_ms,
            });
        } else if (std.mem.eql(u8, role_name, "assistant")) {
            const content = message.get("content") orelse continue;
            try appendAssistantContent(allocator, &messages, content, timestamp_ms);
        } else if (std.mem.eql(u8, role_name, "toolResult")) {
            const content = message.get("content") orelse continue;
            const text = (try ownedTextContent(allocator, content)) orelse continue;
            errdefer allocator.free(text);
            try messages.append(allocator, .{
                .role = .tool,
                .kind = .tool_result,
                .content = text,
                .timestamp_ms = timestamp_ms,
            });
        }
    }

    return try messages.toOwnedSlice(allocator);
}

pub fn freeMetadata(allocator: std.mem.Allocator, meta: types.SessionMeta) void {
    allocator.free(meta.session_id);
    allocator.free(meta.title);
    allocator.free(meta.summary);
    allocator.free(meta.project_dir);
    allocator.free(meta.source_path);
}

pub fn siblingPath(allocator: std.mem.Allocator, source_path: []const u8, file_name: []const u8) ParseError!?[]u8 {
    const dir = parentDir(source_path);
    if (dir.len == 0) return null;
    const sep: []const u8 = if (std.mem.indexOfScalar(u8, source_path, '\\') != null and
        std.mem.indexOfScalar(u8, source_path, '/') == null) "\\" else "/";
    return try std.mem.concat(allocator, u8, &.{ dir, sep, file_name });
}

pub fn freeTranscript(allocator: std.mem.Allocator, messages: []types.TranscriptMessage) void {
    freeTranscriptList(allocator, messages);
    allocator.free(messages);
}

fn initMetadata(allocator: std.mem.Allocator, source_path: []const u8) ParseError!types.SessionMeta {
    const session_id = try allocator.dupe(u8, "");
    errdefer allocator.free(session_id);
    const title = try allocator.dupe(u8, "");
    errdefer allocator.free(title);
    const summary = try allocator.dupe(u8, "");
    errdefer allocator.free(summary);
    const project_dir = try allocator.dupe(u8, "");
    errdefer allocator.free(project_dir);
    const source_path_owned = try allocator.dupe(u8, source_path);

    return .{
        .provider = .minimax,
        .session_id = session_id,
        .title = title,
        .summary = summary,
        .project_dir = project_dir,
        .source_path = source_path_owned,
        .resume_kind = .minimax_resume,
    };
}

fn parseManifestMetadata(allocator: std.mem.Allocator, manifest_json: []const u8, meta: *types.SessionMeta) ParseError!void {
    const trimmed = std.mem.trim(u8, manifest_json, " \t\r\n");
    if (trimmed.len == 0) return;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return;

    const obj = parsed.value.object;
    if (objectString(obj, "sessionId")) |session_id| {
        if (session_id.len > 0) try replaceOwned(allocator, &meta.session_id, session_id);
    }
    updateTimestamp(meta, objectInt(obj, "createdAtMs"));
    updateTimestamp(meta, objectInt(obj, "updatedAtMs"));
}

/// Takes the project folder from the `- Primary working directory: <path>`
/// line of llm-call.json's systemPrompt. `llm_call_json` may be only a prefix
/// of the file, so the line is found in the raw JSON text instead of parsing
/// the whole document; the value is then decoded as a JSON string.
fn parseLlmCallProjectDir(allocator: std.mem.Allocator, llm_call_json: []const u8, meta: *types.SessionMeta) ParseError!void {
    const key = "\"systemPrompt\"";
    const key_idx = std.mem.indexOf(u8, llm_call_json, key) orelse return;
    const marker = "- Primary working directory: ";
    const after_key = llm_call_json[key_idx + key.len ..];
    const start = (std.mem.indexOf(u8, after_key, marker) orelse return) + marker.len;
    const rest = after_key[start..];

    // The value ends at an escaped line break or at the string's closing quote.
    var i: usize = 0;
    const end: usize = while (i < rest.len) {
        switch (rest[i]) {
            '"' => break i,
            '\\' => {
                if (i + 1 >= rest.len) return; // prefix cut inside an escape
                if (rest[i + 1] == 'n' or rest[i + 1] == 'r') break i;
                i += 2;
            },
            else => i += 1,
        }
    } else return; // prefix cut before the line ended

    const quoted = try std.mem.concat(allocator, u8, &.{ "\"", rest[0..end], "\"" });
    defer allocator.free(quoted);
    var parsed = std.json.parseFromSlice([]const u8, allocator, quoted, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer parsed.deinit();
    const cwd = std.mem.trim(u8, parsed.value, " \t");
    if (cwd.len > 0) try replaceOwned(allocator, &meta.project_dir, cwd);
}

fn parseMessagesMetadata(allocator: std.mem.Allocator, messages_jsonl: []const u8, meta: *types.SessionMeta) ParseError!void {
    var lines = std.mem.splitScalar(u8, messages_jsonl, '\n');
    while (lines.next()) |line| {
        var parsed = (try parseLine(allocator, line)) orelse continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;

        const message = objectObject(parsed.value.object, "message") orelse continue;
        const role_name = objectString(message, "role") orelse continue;
        const timestamp_ms = objectInt(message, "timestamp");

        var added: u32 = 0;
        if (std.mem.eql(u8, role_name, "user")) {
            const content = message.get("content") orelse continue;
            if (try ownedUserText(allocator, content, message)) |text| {
                defer allocator.free(text);
                added = 1;
                if (meta.title.len == 0) try replaceOwned(allocator, &meta.title, text);
            }
        } else if (std.mem.eql(u8, role_name, "assistant")) {
            const content = message.get("content") orelse continue;
            added = countAssistantItems(content);
        } else if (std.mem.eql(u8, role_name, "toolResult")) {
            const content = message.get("content") orelse continue;
            if (firstText(content)) |text| {
                if (text.len > 0) added = 1;
            }
        }

        if (added > 0) {
            meta.message_count += added;
            updateTimestamp(meta, timestamp_ms);
        }
    }
}

fn appendAssistantContent(
    allocator: std.mem.Allocator,
    messages: *std.ArrayListUnmanaged(types.TranscriptMessage),
    value: std.json.Value,
    timestamp_ms: i64,
) ParseError!void {
    switch (value) {
        .string => |text| try appendBorrowed(allocator, messages, .assistant, .normal, text, timestamp_ms),
        .array => |items| {
            var text_buf: std.ArrayListUnmanaged(u8) = .empty;
            defer text_buf.deinit(allocator);
            for (items.items) |item| {
                if (item != .object) continue;
                const item_type = objectString(item.object, "type") orelse continue;
                if (std.mem.eql(u8, item_type, "text")) {
                    if (objectString(item.object, "text")) |text| {
                        try appendText(allocator, &text_buf, text);
                    }
                } else if (std.mem.eql(u8, item_type, "toolCall")) {
                    if (text_buf.items.len > 0) {
                        try appendBorrowed(allocator, messages, .assistant, .normal, text_buf.items, timestamp_ms);
                        text_buf.clearRetainingCapacity();
                    }
                    const name = objectString(item.object, "name") orelse continue;
                    try appendBorrowed(allocator, messages, .assistant, .tool_call, name, timestamp_ms);
                }
            }
            if (text_buf.items.len > 0) {
                try appendBorrowed(allocator, messages, .assistant, .normal, text_buf.items, timestamp_ms);
            }
        },
        else => {},
    }
}

fn countAssistantItems(value: std.json.Value) u32 {
    return switch (value) {
        .string => |text| if (text.len > 0) 1 else 0,
        .array => |items| blk: {
            var count: u32 = 0;
            var has_text = false;
            for (items.items) |item| {
                if (item != .object) continue;
                const item_type = objectString(item.object, "type") orelse continue;
                if (std.mem.eql(u8, item_type, "text")) {
                    if (objectString(item.object, "text")) |text| {
                        if (text.len > 0) has_text = true;
                    }
                } else if (std.mem.eql(u8, item_type, "toolCall")) {
                    if (has_text) {
                        count += 1;
                        has_text = false;
                    }
                    if (objectString(item.object, "name")) |name| {
                        if (name.len > 0) count += 1;
                    }
                }
            }
            if (has_text) count += 1;
            break :blk count;
        },
        else => 0,
    };
}

/// What the user typed in a user message, following the runtime's own
/// `readGenuineUserQueryText`: `genuineUserQueryText` when present, else the
/// `canonicalTextRange` slice of the message's single text block. The range is
/// in UTF-16 code units (JavaScript string offsets), not UTF-8 bytes. Without
/// either, the text with every `<system-reminder>` block removed.
fn ownedUserText(
    allocator: std.mem.Allocator,
    content: std.json.Value,
    message: std.json.ObjectMap,
) ParseError!?[]u8 {
    if (objectString(message, "genuineUserQueryText")) |genuine| {
        const trimmed = std.mem.trim(u8, genuine, " \t\r\n");
        if (trimmed.len > 0) return try allocator.dupe(u8, trimmed);
    }

    if (singleText(content)) |text| {
        if (canonicalSlice(text, message)) |slice| {
            const trimmed = std.mem.trim(u8, slice, " \t\r\n");
            if (trimmed.len > 0) return try allocator.dupe(u8, trimmed);
        }
    }

    const raw = (try ownedTextContent(allocator, content)) orelse return null;
    defer allocator.free(raw);
    return try ownedWithoutSystemReminders(allocator, raw);
}

/// The text of a content value holding exactly one text block, as the runtime
/// requires before it applies `canonicalTextRange`.
fn singleText(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |text| text,
        .array => |items| blk: {
            var found: ?[]const u8 = null;
            for (items.items) |item| {
                if (item != .object) continue;
                if (!std.mem.eql(u8, objectString(item.object, "type") orelse "", "text")) continue;
                if (found != null) break :blk null;
                found = objectString(item.object, "text") orelse break :blk null;
            }
            break :blk found;
        },
        else => null,
    };
}

fn canonicalSlice(text: []const u8, message: std.json.ObjectMap) ?[]const u8 {
    const range = objectObject(message, "canonicalTextRange") orelse return null;
    const start_i = objectInt(range, "startOffset");
    const end_i = objectInt(range, "endOffset");
    if (start_i < 0 or end_i <= start_i) return null;
    const start = utf16OffsetToByte(text, @intCast(start_i)) orelse return null;
    const end = utf16OffsetToByte(text, @intCast(end_i)) orelse return null;
    return text[start..end];
}

/// The UTF-8 byte index of a UTF-16 code-unit offset into `text`, or null when
/// the offset is past the end, splits a surrogate pair, or `text` is not UTF-8.
fn utf16OffsetToByte(text: []const u8, offset: usize) ?usize {
    var units: usize = 0;
    var i: usize = 0;
    while (units < offset) {
        if (i >= text.len) return null;
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return null;
        if (i + len > text.len) return null;
        const cp = std.unicode.utf8Decode(text[i..][0..len]) catch return null;
        units += if (cp >= 0x10000) 2 else 1;
        i += len;
    }
    return if (units == offset) i else null;
}

/// `raw` without its `<system-reminder>…</system-reminder>` blocks (the runtime
/// puts them before the query and appends more after it), trimmed; null when
/// nothing is left. An unclosed reminder is dropped to the end of the text.
fn ownedWithoutSystemReminders(allocator: std.mem.Allocator, raw: []const u8) ParseError!?[]u8 {
    const open_tag = "<system-reminder>";
    const close_tag = "</system-reminder>";
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);

    var rest = raw;
    while (std.mem.indexOf(u8, rest, open_tag)) |open_idx| {
        try out.appendSlice(allocator, rest[0..open_idx]);
        const after_open = rest[open_idx + open_tag.len ..];
        const close_idx = std.mem.indexOf(u8, after_open, close_tag) orelse {
            rest = "";
            break;
        };
        rest = after_open[close_idx + close_tag.len ..];
    }
    try out.appendSlice(allocator, rest);

    const trimmed = std.mem.trim(u8, out.items, " \t\r\n");
    if (trimmed.len == 0) return null;
    return try allocator.dupe(u8, trimmed);
}

fn appendBorrowed(
    allocator: std.mem.Allocator,
    messages: *std.ArrayListUnmanaged(types.TranscriptMessage),
    role: types.MessageRole,
    kind: types.MessageKind,
    content: []const u8,
    timestamp_ms: i64,
) ParseError!void {
    if (content.len == 0) return;
    const owned = try allocator.dupe(u8, content);
    errdefer allocator.free(owned);
    try messages.append(allocator, .{ .role = role, .kind = kind, .content = owned, .timestamp_ms = timestamp_ms });
}

fn ownedTextContent(allocator: std.mem.Allocator, value: std.json.Value) ParseError!?[]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    switch (value) {
        .string => |text| try appendText(allocator, &out, text),
        .object => |obj| if (objectString(obj, "text")) |text| try appendText(allocator, &out, text),
        .array => |items| for (items.items) |item| {
            if (item != .object) continue;
            if (!std.mem.eql(u8, objectString(item.object, "type") orelse "", "text")) continue;
            if (objectString(item.object, "text")) |text| try appendText(allocator, &out, text);
        },
        else => {},
    }

    if (out.items.len == 0) {
        out.deinit(allocator);
        return null;
    }
    return try out.toOwnedSlice(allocator);
}

fn appendText(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), text: []const u8) ParseError!void {
    if (text.len == 0) return;
    if (out.items.len > 0) try out.append(allocator, '\n');
    try out.appendSlice(allocator, text);
}

fn firstText(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |text| text,
        .object => |obj| objectString(obj, "text"),
        .array => |items| for (items.items) |item| {
            if (item != .object) continue;
            if (!std.mem.eql(u8, objectString(item.object, "type") orelse "", "text")) continue;
            if (objectString(item.object, "text")) |text| break text;
        } else null,
        else => null,
    };
}

fn sessionIdFromPath(allocator: std.mem.Allocator, source_path: []const u8) ParseError![]u8 {
    const dir = parentDir(source_path);
    const segment = baseName(dir);
    if (std.mem.indexOf(u8, segment, "session_")) |idx| {
        const encoded = segment[idx + "session_".len ..];
        if (encoded.len > 0) {
            const decoder = std.base64.url_safe_no_pad.Decoder;
            if (decoder.calcSizeForSlice(encoded)) |decoded_len| {
                const decoded = try allocator.alloc(u8, decoded_len);
                errdefer allocator.free(decoded);
                if (decoder.decode(decoded, encoded)) |_| {
                    if (decoded.len > 0 and std.unicode.utf8ValidateSlice(decoded)) return decoded;
                } else |_| {}
                allocator.free(decoded);
            } else |_| {}
        }
    }
    if (segment.len > 0) return try allocator.dupe(u8, segment);
    return try allocator.dupe(u8, baseName(source_path));
}

fn parentDir(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/\\");
    const slash = std.mem.lastIndexOfAny(u8, trimmed, "/\\") orelse return "";
    return trimmed[0..slash];
}

fn baseName(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/\\");
    const slash = std.mem.lastIndexOfAny(u8, trimmed, "/\\") orelse return trimmed;
    return trimmed[slash + 1 ..];
}

fn updateTimestamp(meta: *types.SessionMeta, timestamp_ms: i64) void {
    if (timestamp_ms <= 0) return;
    if (meta.created_at_ms == 0 or timestamp_ms < meta.created_at_ms) meta.created_at_ms = timestamp_ms;
    if (timestamp_ms > meta.last_active_at_ms) meta.last_active_at_ms = timestamp_ms;
}

fn parseLine(allocator: std.mem.Allocator, line: []const u8) ParseError!?std.json.Parsed(std.json.Value) {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return null;
    return std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

fn objectObject(obj: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .object => |nested| nested,
        else => null,
    };
}

fn objectString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = obj.get(key) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

fn objectInt(obj: std.json.ObjectMap, key: []const u8) i64 {
    const value = obj.get(key) orelse return 0;
    return switch (value) {
        .integer => |n| n,
        else => 0,
    };
}

fn replaceOwned(allocator: std.mem.Allocator, slot: *[]const u8, value: []const u8) ParseError!void {
    const owned = try allocator.dupe(u8, value);
    allocator.free(slot.*);
    slot.* = owned;
}

fn freeTranscriptList(allocator: std.mem.Allocator, messages: []types.TranscriptMessage) void {
    for (messages) |msg| allocator.free(msg.content);
}

test "provider_minimax: parses manifest, llm-call project dir, and messages metadata" {
    const allocator = std.testing.allocator;
    const manifest =
        \\{"schemaVersion":1,"sessionId":"mvs_bd88bb3a6ea84d43927a3bbdde3f82f5","createdAtMs":1797820405599,"updatedAtMs":1797820405599}
    ;
    const llm_call =
        \\{"model":"MiniMax-M3.1-Flash","systemPrompt":"You are MiniMax Code.\nSession environment details:\n- Primary working directory: /home/me/work/wispterm\n- Platform: linux"}
    ;
    const jsonl =
        \\{"message_id":"m1","message":{"role":"user","content":[{"type":"text","text":"<system-reminder>harness</system-reminder>\n\nInspect hello.txt"}],"timestamp":1797820406000,"canonicalTextRange":{"startOffset":44,"endOffset":61}}}
        \\{"message_id":"m2","message":{"role":"assistant","content":[{"type":"thinking","thinking":"plan"},{"type":"toolCall","id":"c1","name":"run_code","arguments":{}}],"timestamp":1797820407000}}
        \\{"message_id":"m3","message":{"role":"toolResult","toolCallId":"c1","toolName":"run_code","content":[{"type":"text","text":"hello.txt exists"}],"timestamp":1797820407500}}
        \\{"message_id":"m4","message":{"role":"assistant","content":[{"type":"text","text":"FOUND"}],"timestamp":1797820408000}}
    ;

    const meta = try parseMetadata(
        allocator,
        "/home/me/.minimax/v2/sessions/2026/12/21/02-33-25-599-session_bXZzX2JkODhiYjNhNmVhODRkNDM5MjdhM2JiZGRlM2Y4MmY1/messages.jsonl",
        jsonl,
        manifest,
        llm_call,
    );
    defer freeMetadata(allocator, meta);

    try std.testing.expectEqual(types.ProviderId.minimax, meta.provider);
    try std.testing.expectEqual(types.ResumeKind.minimax_resume, meta.resume_kind);
    try std.testing.expectEqualStrings("mvs_bd88bb3a6ea84d43927a3bbdde3f82f5", meta.session_id);
    try std.testing.expectEqualStrings("Inspect hello.txt", meta.title);
    try std.testing.expectEqualStrings("/home/me/work/wispterm", meta.project_dir);
    try std.testing.expectEqual(@as(u32, 4), meta.message_count);
    try std.testing.expectEqual(@as(i64, 1797820405599), meta.created_at_ms);
    try std.testing.expectEqual(@as(i64, 1797820408000), meta.last_active_at_ms);
}

test "provider_minimax: parses transcript with canonicalTextRange, toolCall, toolResult, and skips thinking" {
    const allocator = std.testing.allocator;
    const jsonl =
        \\{"message_id":"m1","message":{"role":"user","content":[{"type":"text","text":"<system-reminder>ctx</system-reminder>\n\nCheck status"}],"timestamp":1000,"canonicalTextRange":{"startOffset":40,"endOffset":52}}}
        \\not valid json
        \\{"message_id":"m2","message":{"role":"assistant","content":[{"type":"thinking","thinking":"internal"},{"type":"toolCall","id":"c1","name":"run_code"}],"timestamp":2000}}
        \\{"message_id":"m3","message":{"role":"toolResult","content":[{"type":"text","text":"ok"}],"timestamp":3000}}
        \\{"message_id":"m4","message":{"role":"assistant","content":[{"type":"text","text":"All good"}],"timestamp":4000}}
    ;

    const messages = try parseTranscript(allocator, jsonl);
    defer freeTranscript(allocator, messages);

    try std.testing.expectEqual(@as(usize, 4), messages.len);
    try std.testing.expectEqual(types.MessageRole.user, messages[0].role);
    try std.testing.expectEqualStrings("Check status", messages[0].content);
    try std.testing.expectEqual(types.MessageRole.assistant, messages[1].role);
    try std.testing.expectEqual(types.MessageKind.tool_call, messages[1].kind);
    try std.testing.expectEqualStrings("run_code", messages[1].content);
    try std.testing.expectEqual(types.MessageRole.tool, messages[2].role);
    try std.testing.expectEqual(types.MessageKind.tool_result, messages[2].kind);
    try std.testing.expectEqualStrings("ok", messages[2].content);
    try std.testing.expectEqual(types.MessageRole.assistant, messages[3].role);
    try std.testing.expectEqual(types.MessageKind.normal, messages[3].kind);
    try std.testing.expectEqualStrings("All good", messages[3].content);
}

test "provider_minimax: decodes fallback session id from path and strips system reminders without range" {
    const allocator = std.testing.allocator;
    const jsonl =
        \\{"message_id":"m1","message":{"role":"user","content":[{"type":"text","text":"<system-reminder>harness</system-reminder>\n\nFix parser"}],"timestamp":5000}}
    ;
    const meta = try parseMetadata(
        allocator,
        "C:\\Users\\me\\.minimax\\v2\\sessions\\2026\\12\\21\\02-33-25-599-session_bXZzX2JkODhiYjNhNmVhODRkNDM5MjdhM2JiZGRlM2Y4MmY1\\messages.jsonl",
        jsonl,
        "",
        "",
    );
    defer freeMetadata(allocator, meta);

    try std.testing.expectEqualStrings("mvs_bd88bb3a6ea84d43927a3bbdde3f82f5", meta.session_id);
    try std.testing.expectEqualStrings("Fix parser", meta.title);
    try std.testing.expectEqual(@as(u32, 1), meta.message_count);
}

test "provider_minimax: canonicalTextRange counts UTF-16 code units, not bytes" {
    const allocator = std.testing.allocator;
    // "<system-reminder>日期</system-reminder>\n\n" is 39 UTF-16 units but 43
    // bytes, so a byte slice of 39..51 would cut the reminder, not the query.
    const jsonl =
        \\{"message_id":"m1","message":{"role":"user","content":[{"type":"text","text":"<system-reminder>日期</system-reminder>\n\n检查 hello.txt"}],"timestamp":1000,"canonicalTextRange":{"startOffset":39,"endOffset":51}}}
    ;
    const messages = try parseTranscript(allocator, jsonl);
    defer freeTranscript(allocator, messages);
    try std.testing.expectEqual(@as(usize, 1), messages.len);
    try std.testing.expectEqualStrings("检查 hello.txt", messages[0].content);

    const meta = try parseMetadata(allocator, "/s/2026/12/21/x-session_abc/messages.jsonl", jsonl, "", "");
    defer freeMetadata(allocator, meta);
    try std.testing.expectEqualStrings("检查 hello.txt", meta.title);
}

test "provider_minimax: utf16 offsets reject split surrogate pairs and overruns" {
    const text = "a😀b"; // 'a' = 1 unit, the emoji = 2 units, 'b' = 1 unit
    try std.testing.expectEqual(@as(?usize, 0), utf16OffsetToByte(text, 0));
    try std.testing.expectEqual(@as(?usize, 1), utf16OffsetToByte(text, 1));
    try std.testing.expectEqual(@as(?usize, null), utf16OffsetToByte(text, 2));
    try std.testing.expectEqual(@as(?usize, 5), utf16OffsetToByte(text, 3));
    try std.testing.expectEqual(@as(?usize, 6), utf16OffsetToByte(text, 4));
    try std.testing.expectEqual(@as(?usize, null), utf16OffsetToByte(text, 5));
}

test "provider_minimax: prefers genuineUserQueryText and strips trailing reminders" {
    const allocator = std.testing.allocator;
    const jsonl =
        \\{"message_id":"m1","message":{"role":"user","content":[{"type":"text","text":"<envelope>Ship it</envelope>"}],"timestamp":1000,"canonicalTextRange":{"startOffset":0,"endOffset":0},"genuineUserQueryText":"Ship it"}}
        \\{"message_id":"m2","message":{"role":"user","content":[{"type":"text","text":"<system-reminder>a</system-reminder>\n修复解析器\n<system-reminder>b</system-reminder>"}],"timestamp":2000}}
    ;
    const messages = try parseTranscript(allocator, jsonl);
    defer freeTranscript(allocator, messages);
    try std.testing.expectEqual(@as(usize, 2), messages.len);
    try std.testing.expectEqualStrings("Ship it", messages[0].content);
    try std.testing.expectEqualStrings("修复解析器", messages[1].content);
}

test "provider_minimax: project dir comes from a prefix of llm-call.json" {
    const allocator = std.testing.allocator;
    const path = "/s/2026/12/21/x-session_abc/messages.jsonl";

    // Escaped Windows path, followed by large tool schemas the prefix never reaches.
    const windows =
        \\{"api":"anthropic-messages","model":"m","systemPrompt":"# Environment\n- Primary working directory: C:\\Users\\me\\项目 \"x\"\n- Platform: win32","tools":[{"name":"run_code","description":"- Primary working directory: /wrong"
    ;
    const meta = try parseMetadata(allocator, path, "", "", windows);
    defer freeMetadata(allocator, meta);
    try std.testing.expectEqualStrings("C:\\Users\\me\\项目 \"x\"", meta.project_dir);

    // A prefix cut inside the path leaves the folder unknown rather than wrong.
    const cut =
        \\{"model":"m","systemPrompt":"- Primary working directory: /home/me/wo
    ;
    const cut_meta = try parseMetadata(allocator, path, "", "", cut);
    defer freeMetadata(allocator, cut_meta);
    try std.testing.expectEqualStrings("", cut_meta.project_dir);

    // The working-directory line is the last line of the prompt.
    const last_line =
        \\{"model":"m","systemPrompt":"x\n- Primary working directory: /home/me/work"}
    ;
    const last_meta = try parseMetadata(allocator, path, "", "", last_line);
    defer freeMetadata(allocator, last_meta);
    try std.testing.expectEqualStrings("/home/me/work", last_meta.project_dir);
}
