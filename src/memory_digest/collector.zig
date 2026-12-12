//! Local filesystem collection (spec §6): enumerate provider logs, compare
//! against cursors, parse only changed files, and return sessions carrying
//! just their new messages. Remote sources (wsl/ssh) arrive in M3 via the
//! existing ScannerHost abstraction.
const app_io = @import("../runtime.zig");
const std = @import("std");
const ai_types = @import("../terminal_agents/sessions/types.zig");
const provider_claude = @import("../terminal_agents/sessions/provider_claude.zig");
const provider_kimi = @import("../terminal_agents/sessions/provider_kimi.zig");
const provider_codex = @import("../terminal_agents/sessions/provider_codex.zig");
const provider_wispterm = @import("provider_wispterm.zig");
const cursors_mod = @import("cursors.zig");
const types = @import("types.zig");

pub const SOURCE_LOCAL = "local";
const MAX_FILE_BYTES = 64 * 1024 * 1024;

pub const LocalRoots = struct {
    kimi_sessions_dir: ?[]const u8 = null,
    grok_sessions_dir: ?[]const u8 = null,
    /// e.g. <home>/.claude/projects
    claude_projects_dir: ?[]const u8 = null,
    /// e.g. <home>/.codex/sessions
    codex_sessions_dir: ?[]const u8 = null,
    /// e.g. <config>/agent-history/sessions
    wispterm_sessions_dir: ?[]const u8 = null,
};

pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    sessions: []types.CollectedSession = &.{},
    /// Per-provider candidate file counts, e.g. "claude: 3 files; codex: 1
    /// files; wispterm: 2 files" (spec §13 diagnostics). Arena-owned.
    detail: []const u8 = "",

    pub fn deinit(self: *Result) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

const Ctx = struct {
    gpa: std.mem.Allocator,
    alloc: std.mem.Allocator, // result arena
    list: *std.ArrayListUnmanaged(types.CollectedSession),
    cur: *cursors_mod.Set,
    min_mtime_ns: i128,
    claude_files: u32 = 0,
    codex_files: u32 = 0,
    kimi_files: u32 = 0,
    grok_files: u32 = 0,
    wispterm_files: u32 = 0,
};

pub fn collectLocal(gpa: std.mem.Allocator, roots: LocalRoots, cur: *cursors_mod.Set, min_mtime_ns: i128) !Result {
    var result: Result = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    errdefer result.deinit();
    var list: std.ArrayListUnmanaged(types.CollectedSession) = .empty;
    var ctx: Ctx = .{
        .gpa = gpa,
        .alloc = result.arena.allocator(),
        .list = &list,
        .cur = cur,
        .min_mtime_ns = min_mtime_ns,
    };

    if (roots.claude_projects_dir) |root| try collectClaude(&ctx, root);
    if (roots.codex_sessions_dir) |root| try collectTree(&ctx, root, .codex);
    if (roots.kimi_sessions_dir) |root| try collectTree(&ctx, root, .kimi);
    if (roots.grok_sessions_dir) |root| try collectTree(&ctx, root, .grok);
    if (roots.wispterm_sessions_dir) |root| try collectWispterm(&ctx, root);

    result.sessions = try list.toOwnedSlice(ctx.alloc);
    result.detail = try std.fmt.allocPrint(result.arena.allocator(), "claude: {d} files; codex: {d} files; kimi: {d} files; grok: {d} files; wispterm: {d} files", .{ ctx.claude_files, ctx.codex_files, ctx.kimi_files, ctx.grok_files, ctx.wispterm_files });
    return result;
}

fn collectClaude(ctx: *Ctx, root: []const u8) !void {
    var dir = std.Io.Dir.cwd().openDir(app_io.io(), root, .{ .iterate = true }) catch return;
    defer dir.close(app_io.io());
    var it = dir.iterate();
    while (try it.next(app_io.io())) |proj| {
        if (proj.kind != .directory) continue;
        var pdir = dir.openDir(app_io.io(), proj.name, .{ .iterate = true }) catch continue;
        defer pdir.close(app_io.io());
        var fit = pdir.iterate();
        while (try fit.next(app_io.io())) |ent| {
            if (ent.kind != .file or !std.mem.endsWith(u8, ent.name, ".jsonl")) continue;
            const path = try std.fs.path.join(ctx.alloc, &.{ root, proj.name, ent.name });
            try collectJsonlFile(ctx, .claude, path, pdir, ent.name);
        }
    }
}

fn collectTree(ctx: *Ctx, root: []const u8, provider: types.DigestProvider) !void {
    var dir = std.Io.Dir.cwd().openDir(app_io.io(), root, .{ .iterate = true }) catch return;
    defer dir.close(app_io.io());
    var walker = try dir.walk(ctx.gpa);
    defer walker.deinit();
    while (true) {
        const ent = (walker.next(app_io.io()) catch break) orelse break;
        if (ent.kind != .file or !std.mem.endsWith(u8, ent.basename, ".jsonl")) continue;
        if (provider == .grok and !std.mem.eql(u8, ent.basename, "updates.jsonl")) continue;
        const path = try std.fs.path.join(ctx.alloc, &.{ root, ent.path });
        if (provider == .kimi and !std.mem.endsWith(u8, path, "agents/main/wire.jsonl") and !std.mem.endsWith(u8, path, "agents\\main\\wire.jsonl")) continue;
        try collectJsonlFile(ctx, provider, path, ent.dir, ent.basename);
    }
}

fn collectJsonlFile(ctx: *Ctx, provider: types.DigestProvider, path: []const u8, dir: std.Io.Dir, name: []const u8) !void {
    switch (provider) {
        .claude => ctx.claude_files += 1,
        .codex => ctx.codex_files += 1,
        .kimi => ctx.kimi_files += 1,
        .grok => ctx.grok_files += 1,
        else => {},
    }
    const stat = dir.statFile(app_io.io(), name, .{}) catch return; // transient: retry next run
    if (stat.mtime.toNanoseconds() < ctx.min_mtime_ns) return; // backfill window (spec §6)
    const start = ctx.cur.pendingFrom(SOURCE_LOCAL, provider, path, stat.size, stat.mtime.toNanoseconds()) orelse return;
    const bytes = dir.readFileAlloc(app_io.io(), name, ctx.gpa, .limited(MAX_FILE_BYTES)) catch |err| switch (err) {
        error.StreamTooLong => {
            // Remember the stamp so the oversize file is not retried hot.
            try ctx.cur.update(SOURCE_LOCAL, provider, path, stat.size, stat.mtime.toNanoseconds(), 0);
            return;
        },
        else => return,
    };
    defer ctx.gpa.free(bytes);

    if (provider == .grok) {
        const summary = try grokSummary(ctx.alloc, path);
        try ingestGrok(ctx.alloc, ctx.list, ctx.cur, SOURCE_LOCAL, path, stat.size, stat.mtime.toNanoseconds(), bytes, start, summary);
        return;
    }
    const state = if (provider == .kimi) try kimiSidecar(ctx.alloc, path, false) else "";
    const index = if (provider == .kimi) try kimiSidecar(ctx.alloc, path, true) else "";
    try ingestJsonlBytes(ctx.gpa, ctx.alloc, ctx.list, ctx.cur, provider, SOURCE_LOCAL, path, stat.size, stat.mtime.toNanoseconds(), bytes, start, state, index);
}

/// Shared "bytes -> CollectedSession" pipeline for claude/codex jsonl
/// transcripts (spec §6/M3): parse metadata, drop subagent sessions, parse
/// the transcript, slice to only-new messages against `start`, and either
/// emit a CollectedSession into `list` or stamp the cursor for skip paths
/// (subagent / no-new-messages). Used by both local (collectJsonlFile) and
/// remote (remote.zig collectRemote) collection so their skip/emit semantics
/// stay identical. Does NOT advance the cursor for emitted sessions — that
/// remains run.zig's job (see emit()'s comment).
pub fn ingestJsonlBytes(
    gpa: std.mem.Allocator,
    alloc: std.mem.Allocator, // output arena
    list: *std.ArrayListUnmanaged(types.CollectedSession),
    cur: *cursors_mod.Set,
    provider: types.DigestProvider,
    source_id: []const u8,
    path: []const u8,
    size: u64,
    mtime_ns: i128,
    bytes: []const u8,
    start: u32,
    kimi_state: []const u8,
    kimi_index: []const u8,
) !void {
    const meta = switch (provider) {
        .claude => try provider_claude.parseMetadata(gpa, path, bytes),
        .codex => try provider_codex.parseMetadata(gpa, path, bytes),
        .kimi => try provider_kimi.parseMetadata(gpa, path, bytes, kimi_state, kimi_index),
        else => unreachable,
    };
    defer switch (provider) {
        .claude => provider_claude.freeMetadata(gpa, meta),
        .codex => provider_codex.freeMetadata(gpa, meta),
        .kimi => provider_kimi.freeMetadata(gpa, meta),
        else => unreachable,
    };
    if (ai_types.isSubagentSession(meta)) {
        try cur.update(source_id, provider, path, size, mtime_ns, 0);
        return;
    }

    const transcript = switch (provider) {
        .claude => try provider_claude.parseTranscript(gpa, bytes),
        .codex => try provider_codex.parseTranscript(gpa, bytes),
        .kimi => try provider_kimi.parseTranscript(gpa, bytes),
        else => unreachable,
    };
    defer switch (provider) {
        .claude => provider_claude.freeTranscript(gpa, transcript),
        .codex => provider_codex.freeTranscript(gpa, transcript),
        .kimi => provider_kimi.freeTranscript(gpa, transcript),
        else => unreachable,
    };

    try emit(alloc, list, cur, provider, source_id, path, size, mtime_ns, .{
        .session_id = meta.session_id,
        .title = meta.title,
        .project_path = meta.project_dir,
        .started_at_ms = meta.created_at_ms,
        .ended_at_ms = meta.last_active_at_ms,
    }, transcript, start);
}

fn collectWispterm(ctx: *Ctx, root: []const u8) !void {
    var dir = std.Io.Dir.cwd().openDir(app_io.io(), root, .{ .iterate = true }) catch return;
    defer dir.close(app_io.io());
    var it = dir.iterate();
    while (try it.next(app_io.io())) |ent| {
        if (ent.kind != .file or !std.mem.endsWith(u8, ent.name, ".json")) continue;
        ctx.wispterm_files += 1;
        const path = try std.fs.path.join(ctx.alloc, &.{ root, ent.name });
        const stat = dir.statFile(app_io.io(), ent.name, .{}) catch continue;
        if (stat.mtime.toNanoseconds() < ctx.min_mtime_ns) continue;
        const start = ctx.cur.pendingFrom(SOURCE_LOCAL, .wispterm, path, stat.size, stat.mtime.toNanoseconds()) orelse continue;
        const bytes = dir.readFileAlloc(app_io.io(), ent.name, ctx.gpa, .limited(provider_wispterm.MAX_SESSION_BYTES)) catch continue;
        defer ctx.gpa.free(bytes);

        var parse_arena = std.heap.ArenaAllocator.init(ctx.gpa);
        defer parse_arena.deinit();
        const sess = provider_wispterm.parse(parse_arena.allocator(), bytes) catch {
            // Unparseable file: stamp it so we do not retry hot.
            try ctx.cur.update(SOURCE_LOCAL, .wispterm, path, stat.size, stat.mtime.toNanoseconds(), 0);
            continue;
        };
        try emit(ctx.alloc, ctx.list, ctx.cur, .wispterm, SOURCE_LOCAL, path, stat.size, stat.mtime.toNanoseconds(), .{
            .session_id = sess.session_id,
            .title = sess.title,
            .project_path = sess.cwd,
            .started_at_ms = sess.created_at_ms,
            .ended_at_ms = sess.updated_at_ms,
        }, sess.messages, start);
    }
}

fn kimiSidecar(arena: std.mem.Allocator, wire_path: []const u8, index: bool) ![]const u8 {
    const filename = (if (index) try provider_kimi.kimiIndexPath(arena, wire_path) else try provider_kimi.kimiStatePath(arena, wire_path)) orelse return "";
    return std.Io.Dir.cwd().readFileAlloc(app_io.io(), filename, arena, .limited(2 * 1024 * 1024)) catch "";
}

fn grokSummary(arena: std.mem.Allocator, updates_path: []const u8) ![]const u8 {
    const path = try std.fs.path.join(arena, &.{ std.fs.path.dirname(updates_path) orelse return "", "summary.json" });
    return std.Io.Dir.cwd().readFileAlloc(app_io.io(), path, arena, .limited(2 * 1024 * 1024)) catch "";
}

pub fn ingestGrok(arena: std.mem.Allocator, list: *std.ArrayListUnmanaged(types.CollectedSession), cur: *cursors_mod.Set, source_id: []const u8, path: []const u8, size: u64, mtime_ns: i128, updates: []const u8, start: u32, summary: []const u8) !void {
    const session = @import("provider_grok.zig").parse(arena, summary, updates) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return, // Metadata can be mid-write; don't advance the cursor.
    };
    if (session.subagent) {
        try cur.update(source_id, .grok, path, size, mtime_ns, 0);
        return;
    }
    try emit(arena, list, cur, .grok, source_id, path, size, mtime_ns, .{
        .session_id = session.session_id,
        .title = session.title,
        .project_path = session.cwd,
        .started_at_ms = if (session.messages.len > 0) session.messages[0].timestamp_ms else 0,
        .ended_at_ms = if (session.messages.len > 0) session.messages[session.messages.len - 1].timestamp_ms else 0,
    }, session.messages, start);
}

const EmitMeta = struct {
    session_id: []const u8,
    title: []const u8,
    project_path: []const u8,
    started_at_ms: i64,
    ended_at_ms: i64,
};

fn emit(
    alloc: std.mem.Allocator, // output arena
    list: *std.ArrayListUnmanaged(types.CollectedSession),
    cur: *cursors_mod.Set,
    provider: types.DigestProvider,
    source_id: []const u8,
    path: []const u8,
    size: u64,
    mtime_ns: i128,
    meta: EmitMeta,
    transcript: []const ai_types.TranscriptMessage,
    start: u32,
) !void {
    const total: u32 = @intCast(transcript.len);
    // Rewritten/truncated file: message count went backwards → reprocess all.
    // ponytail: a revived old session floods once with its full history;
    // acceptable until per-message day slicing lands in M2.
    const from: u32 = if (total < start) 0 else start;
    if (from >= total) {
        try cur.update(source_id, provider, path, size, mtime_ns, total);
        return;
    }
    const fresh = transcript[from..];
    const new_messages = try alloc.alloc(ai_types.TranscriptMessage, fresh.len);
    for (fresh, 0..) |m, i| new_messages[i] = .{
        .role = m.role,
        .kind = m.kind,
        .content = try alloc.dupe(u8, m.content),
        .timestamp_ms = m.timestamp_ms,
    };
    try list.append(alloc, .{
        .provider = provider,
        .source_id = source_id,
        .session_id = try alloc.dupe(u8, meta.session_id),
        .title = try alloc.dupe(u8, meta.title),
        .project_path = try alloc.dupe(u8, meta.project_path),
        .started_at_ms = meta.started_at_ms,
        .ended_at_ms = meta.ended_at_ms,
        .total_messages = total,
        .new_messages = new_messages,
        .source_file = path,
        .file_size = size,
        .file_mtime_ns = mtime_ns,
    });
    // Cursor advancement for produced sessions now belongs to run.zig, so a
    // single session's processing failure can withhold just its cursor
    // (spec §6/§13). Skip paths above (subagent/no-new/oversize/corrupt)
    // still stamp here unchanged.
}

/// Locate a local session file by provider + session id, for backfill of
/// daily entries that predate the source_file field. All three providers
/// name files with the session id in the basename.
pub fn locateSessionFile(
    gpa: std.mem.Allocator,
    alloc: std.mem.Allocator,
    roots: LocalRoots,
    provider: types.DigestProvider,
    session_id: []const u8,
) !?[]const u8 {
    if (session_id.len == 0) return null;
    const root = switch (provider) {
        .claude => roots.claude_projects_dir,
        .codex => roots.codex_sessions_dir,
        .kimi => roots.kimi_sessions_dir,
        .grok => roots.grok_sessions_dir,
        .wispterm => roots.wispterm_sessions_dir,
    } orelse return null;
    var dir = std.Io.Dir.cwd().openDir(app_io.io(), root, .{ .iterate = true }) catch return null;
    defer dir.close(app_io.io());
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (true) {
        const ent = (walker.next(app_io.io()) catch break) orelse break;
        if (ent.kind != .file) continue;
        if (std.mem.indexOf(u8, if (provider == .kimi or provider == .grok) ent.path else ent.basename, session_id) == null) continue;
        if (provider == .kimi and !std.mem.eql(u8, ent.basename, "wire.jsonl")) continue;
        if (provider == .grok and !std.mem.eql(u8, ent.basename, "updates.jsonl")) continue;
        return try std.fs.path.join(alloc, &.{ root, ent.path });
    }
    return null;
}

/// Load one full session (all messages, cursor-independent) for backfill.
/// Returns null when the file is gone, unparseable, or a subagent session.
pub fn loadFullSessionByPath(
    gpa: std.mem.Allocator,
    alloc: std.mem.Allocator,
    provider: types.DigestProvider,
    path: []const u8,
) !?types.CollectedSession {
    const stat = std.Io.Dir.cwd().statFile(app_io.io(), path, .{}) catch return null;
    const bytes = std.Io.Dir.cwd().readFileAlloc(app_io.io(), path, gpa, .limited(MAX_FILE_BYTES)) catch return null;
    defer gpa.free(bytes);

    var scratch = cursors_mod.Set.init(gpa); // backfill never touches real cursors
    defer scratch.deinit();
    var list: std.ArrayListUnmanaged(types.CollectedSession) = .empty;
    defer list.deinit(alloc);

    switch (provider) {
        .grok => try ingestGrok(alloc, &list, &scratch, SOURCE_LOCAL, path, stat.size, stat.mtime.toNanoseconds(), bytes, 0, try grokSummary(alloc, path)),
        .claude, .codex, .kimi => ingestJsonlBytes(gpa, alloc, &list, &scratch, provider, SOURCE_LOCAL, path, stat.size, stat.mtime.toNanoseconds(), bytes, 0, if (provider == .kimi) try kimiSidecar(alloc, path, false) else "", if (provider == .kimi) try kimiSidecar(alloc, path, true) else "") catch return null,
        .wispterm => {
            var parse_arena = std.heap.ArenaAllocator.init(gpa);
            defer parse_arena.deinit();
            const sess = provider_wispterm.parse(parse_arena.allocator(), bytes) catch return null;
            try emit(alloc, &list, &scratch, .wispterm, SOURCE_LOCAL, path, stat.size, stat.mtime.toNanoseconds(), .{
                .session_id = sess.session_id,
                .title = sess.title,
                .project_path = sess.cwd,
                .started_at_ms = sess.created_at_ms,
                .ended_at_ms = sess.updated_at_ms,
            }, sess.messages, 0);
        },
    }
    if (list.items.len == 0) return null; // subagent or empty
    return list.items[0];
}

const CLAUDE_JSONL =
    \\{"sessionId":"claude-abc","cwd":"/home/me/project","timestamp":"2026-05-31T10:00:00.000Z","type":"user","message":{"role":"user","content":"Fix tests"}}
    \\{"sessionId":"claude-abc","cwd":"/home/me/project","timestamp":"2026-05-31T10:01:00.000Z","type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"I will inspect the failure."}]}}
    \\
;

const CLAUDE_EXTRA_LINE =
    \\{"sessionId":"claude-abc","cwd":"/home/me/project","timestamp":"2026-05-31T10:02:00.000Z","type":"user","message":{"role":"user","content":"And lint"}}
    \\
;

const CODEX_JSONL =
    \\{"type":"session_meta","timestamp":"2026-05-31T10:00:00Z","payload":{"id":"codex-abc","cwd":"/home/me/project"}}
    \\{"type":"response_item","timestamp":"2026-05-31T10:01:00Z","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Fix the renderer crash"}]}}
    \\
;

const WISPTERM_JSON =
    \\{"session_id":"session-1-1","title":"Copilot","api_key":"sk-SECRET","created_at":1782311875112,"updated_at":1782311885976,
    \\ "cwd":"/home/me/wisp-project",
    \\ "messages":[{"role":"user","content":"hi","ts":1782311875200},{"role":"assistant","content":"hello","ts":1782311885900}]}
;

fn writeTestFile(dir: std.Io.Dir, sub: []const u8, name: []const u8, content: []const u8) !void {
    try dir.createDirPath(app_io.io(), sub);
    var d = try dir.openDir(app_io.io(), sub, .{});
    defer d.close(app_io.io());
    try d.writeFile(app_io.io(), .{ .sub_path = name, .data = content });
}

test "memory_digest_collector: first run collects all three providers, second run collects none" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(app_io.io(), ".", allocator);
    defer allocator.free(root);

    try writeTestFile(tmp.dir, "claude/proj-a", "claude-abc.jsonl", CLAUDE_JSONL);
    try writeTestFile(tmp.dir, "codex/2026/05/31", "rollout-x.jsonl", CODEX_JSONL);
    try writeTestFile(tmp.dir, "wisp", "session-1-1.json", WISPTERM_JSON);

    const claude_root = try std.fs.path.join(allocator, &.{ root, "claude" });
    defer allocator.free(claude_root);
    const codex_root = try std.fs.path.join(allocator, &.{ root, "codex" });
    defer allocator.free(codex_root);
    const wisp_root = try std.fs.path.join(allocator, &.{ root, "wisp" });
    defer allocator.free(wisp_root);
    const roots: LocalRoots = .{
        .claude_projects_dir = claude_root,
        .codex_sessions_dir = codex_root,
        .wispterm_sessions_dir = wisp_root,
    };

    var cur = cursors_mod.Set.init(allocator);
    defer cur.deinit();

    var first = try collectLocal(allocator, roots, &cur, 0);
    defer first.deinit();
    try std.testing.expectEqual(@as(usize, 3), first.sessions.len);
    try std.testing.expect(std.mem.indexOf(u8, first.detail, "claude:") != null);

    for (first.sessions) |s| {
        if (s.provider == .wispterm) {
            try std.testing.expectEqualStrings("/home/me/wisp-project", s.project_path);
        }
    }

    // emit() no longer advances the cursor for produced sessions — that is
    // now run.zig's job. Confirm the stamp is still the pre-collection one.
    for (first.sessions) |s| {
        try std.testing.expect(cur.pendingFrom(SOURCE_LOCAL, s.provider, s.source_file, s.file_size, s.file_mtime_ns) != null);
    }

    // Simulate run.zig's post-processing cursor advancement.
    for (first.sessions) |s| {
        try cur.update(SOURCE_LOCAL, s.provider, s.source_file, s.file_size, s.file_mtime_ns, s.total_messages);
    }

    var again = try collectLocal(allocator, roots, &cur, 0);
    defer again.deinit();
    try std.testing.expectEqual(@as(usize, 0), again.sessions.len);
}

test "memory_digest_collector: appended lines yield only new messages" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(app_io.io(), ".", allocator);
    defer allocator.free(root);

    try writeTestFile(tmp.dir, "claude/proj-a", "claude-abc.jsonl", CLAUDE_JSONL);
    const claude_root = try std.fs.path.join(allocator, &.{ root, "claude" });
    defer allocator.free(claude_root);
    const roots: LocalRoots = .{ .claude_projects_dir = claude_root };

    var cur = cursors_mod.Set.init(allocator);
    defer cur.deinit();
    var first = try collectLocal(allocator, roots, &cur, 0);
    defer first.deinit();
    try std.testing.expectEqual(@as(usize, 2), first.sessions[0].new_messages.len);

    // Cursor not yet advanced by collectLocal itself (that's run.zig's job).
    try std.testing.expect(cur.pendingFrom(SOURCE_LOCAL, first.sessions[0].provider, first.sessions[0].source_file, first.sessions[0].file_size, first.sessions[0].file_mtime_ns) != null);

    for (first.sessions) |s| {
        try cur.update(SOURCE_LOCAL, s.provider, s.source_file, s.file_size, s.file_mtime_ns, s.total_messages);
    }

    const appended = try std.mem.concat(allocator, u8, &.{ CLAUDE_JSONL, CLAUDE_EXTRA_LINE });
    defer allocator.free(appended);
    try writeTestFile(tmp.dir, "claude/proj-a", "claude-abc.jsonl", appended);

    var second = try collectLocal(allocator, roots, &cur, 0);
    defer second.deinit();
    try std.testing.expectEqual(@as(usize, 1), second.sessions.len);
    try std.testing.expectEqual(@as(usize, 1), second.sessions[0].new_messages.len);
    try std.testing.expectEqualStrings("And lint", second.sessions[0].new_messages[0].content);
    try std.testing.expectEqualStrings("/home/me/project", second.sessions[0].project_path);
}

test "memory_digest_collector: min_mtime skips old files entirely" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(app_io.io(), ".", allocator);
    defer allocator.free(root);
    try writeTestFile(tmp.dir, "claude/proj-a", "claude-abc.jsonl", CLAUDE_JSONL);
    const claude_root = try std.fs.path.join(allocator, &.{ root, "claude" });
    defer allocator.free(claude_root);

    var cur = cursors_mod.Set.init(allocator);
    defer cur.deinit();
    var res = try collectLocal(allocator, .{ .claude_projects_dir = claude_root }, &cur, std.math.maxInt(i128));
    defer res.deinit();
    try std.testing.expectEqual(@as(usize, 0), res.sessions.len);
    try std.testing.expectEqual(@as(usize, 0), cur.entries.items.len);
}

test "memory_digest_collector: subagent sessions are stamped and skipped" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(app_io.io(), ".", allocator);
    defer allocator.free(root);
    const subagent_jsonl =
        \\{"sessionId":"claude-sub","cwd":"/home/me/project","timestamp":"2026-05-31T10:00:00.000Z","type":"user","message":{"role":"user","content":"You are a search agent. Find X."}}
        \\
    ;
    try writeTestFile(tmp.dir, "claude/proj-a", "claude-sub.jsonl", subagent_jsonl);
    const claude_root = try std.fs.path.join(allocator, &.{ root, "claude" });
    defer allocator.free(claude_root);

    var cur = cursors_mod.Set.init(allocator);
    defer cur.deinit();
    var res = try collectLocal(allocator, .{ .claude_projects_dir = claude_root }, &cur, 0);
    defer res.deinit();
    try std.testing.expectEqual(@as(usize, 0), res.sessions.len);
    try std.testing.expectEqual(@as(usize, 1), cur.entries.items.len); // stamped
}

test "memory_digest_collector: missing roots are fine" {
    const allocator = std.testing.allocator;
    var cur = cursors_mod.Set.init(allocator);
    defer cur.deinit();
    var res = try collectLocal(allocator, .{
        .claude_projects_dir = "/nonexistent/claude",
        .codex_sessions_dir = "/nonexistent/codex",
        .wispterm_sessions_dir = "/nonexistent/wisp",
    }, &cur, 0);
    defer res.deinit();
    try std.testing.expectEqual(@as(usize, 0), res.sessions.len);
}

test "collector: locateSessionFile finds codex file by session id substring" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(app_io.io(), "codex/2026/07/05");
    try tmp.dir.writeFile(app_io.io(), .{ .sub_path = "codex/2026/07/05/rollout-2026-07-05T17-00-27-abc-123.jsonl", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(app_io.io(), "codex", a);
    defer a.free(root);

    const found = try locateSessionFile(a, arena, .{ .codex_sessions_dir = root }, .codex, "abc-123");
    try std.testing.expect(found != null);
    try std.testing.expect(std.mem.endsWith(u8, found.?, "rollout-2026-07-05T17-00-27-abc-123.jsonl"));

    const missing = try locateSessionFile(a, arena, .{ .codex_sessions_dir = root }, .codex, "zzz-999");
    try std.testing.expect(missing == null);
}

test "collector: loadFullSessionByPath returns all messages ignoring cursors" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTestFile(tmp.dir, "claude/proj-a", "claude-abc.jsonl", CLAUDE_JSONL);
    const path = try tmp.dir.realPathFileAlloc(app_io.io(), "claude/proj-a/claude-abc.jsonl", a);
    defer a.free(path);

    const sess = (try loadFullSessionByPath(a, arena, .claude, path)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), sess.new_messages.len);
    try std.testing.expectEqual(@as(u32, 2), sess.total_messages);
    try std.testing.expectEqualStrings(path, sess.source_file);

    try std.testing.expect((try loadFullSessionByPath(a, arena, .claude, "/nonexistent.jsonl")) == null);
}
