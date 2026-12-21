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

fn parseLlmCallProjectDir(allocator: std.mem.Allocator, llm_call_json: []const u8, meta: *types.SessionMeta) ParseError!void {
    const trimmed = std.mem.trim(u8, llm_call_json, " \t\r\n");
    if (trimmed.len == 0) return;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return;

    const prompt = objectString(parsed.value.object, "systemPrompt") orelse return;
    const marker = "- Primary working directory: ";
    const start = (std.mem.indexOf(u8, prompt, marker) orelse return) + marker.len;
    const rest = prompt[start..];
    const end = std.mem.indexOfAny(u8, rest, "\r\n") orelse rest.len;
    const cwd = std.mem.trim(u8, rest[0..end], " \t");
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

fn ownedUserText(
    allocator: std.mem.Allocator,
    content: std.json.Value,
    message: std.json.ObjectMap,
) ParseError!?[]u8 {
    const raw = (try ownedTextContent(allocator, content)) orelse return null;
    defer allocator.free(raw);

    if (canonicalSlice(raw, message)) |slice| {
        const trimmed = std.mem.trim(u8, slice, " \t\r\n");
        if (trimmed.len > 0) return try allocator.dupe(u8, trimmed);
    }

    const stripped = stripSystemReminders(raw);
    if (stripped.len == 0) return null;
    return try allocator.dupe(u8, stripped);
}

fn canonicalSlice(raw: []const u8, message: std.json.ObjectMap) ?[]const u8 {
    const range = objectObject(message, "canonicalTextRange") orelse return null;
    const start_i = objectInt(range, "startOffset");
    const end_i = objectInt(range, "endOffset");
    if (start_i < 0 or end_i <= start_i) return null;
    const start: usize = @intCast(start_i);
    const end: usize = @intCast(end_i);
    if (end > raw.len) return null;
    const slice = raw[start..end];
    if (!std.unicode.utf8ValidateSlice(slice)) return null;
    return slice;
}

fn stripSystemReminders(raw: []const u8) []const u8 {
    var rest = std.mem.trimStart(u8, raw, " \t\r\n");
    const open_tag = "<system-reminder>";
    const close_tag = "</system-reminder>";
    while (std.mem.startsWith(u8, rest, open_tag)) {
        const close_idx = std.mem.indexOf(u8, rest, close_tag) orelse break;
        rest = std.mem.trimStart(u8, rest[close_idx + close_tag.len ..], " \t\r\n");
    }
    return std.mem.trim(u8, rest, " \t\r\n");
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
