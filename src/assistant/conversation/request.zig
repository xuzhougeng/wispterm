//! AI-chat request layer: worker-thread bodies, the agent tool loop, provider
//! network calls, request-JSON serialization, and request-message cloning.
//! Mutually imports session.zig for Session/ChatRequest and the (pub) Session-
//! state helpers; references are pointer-based so the cycle is legal in Zig.
const app_io = @import("../../runtime.zig");
const std = @import("std");
const ai_chat = @import("session.zig");
const session_results = @import("session_results.zig");
const tool_replay = @import("tool_replay.zig");
const webread_summary = @import("webread_summary.zig");
const Session = ai_chat.Session;
const ChatRequest = ai_chat.ChatRequest;
const ai_chat_protocol = @import("protocol.zig");
const ai_skill_distill = @import("distill.zig");
const agent_tools = @import("../../agent_tools/mod.zig");
const tool_args = @import("../../agent_tools/args.zig");
const secret_redact = @import("../../credential/redact.zig");
const tool_output = @import("../../agent_tools/output.zig");
const first_party_tools = @import("../../tools/first_party.zig");
const web_search = @import("../../research/web_search.zig");
const web_read = @import("../../research/web_read.zig");
const pubmed = @import("../../research/pubmed.zig");
const ai_chat_types = @import("types.zig");
const question_answer = @import("question_answer.zig");
const followup_promise = @import("followup_promise.zig");
const usage_review = @import("usage_review.zig");
const install_guard = @import("../../agent_tools/install_guard.zig");
const existing_copies = @import("../../agent_tools/existing_copies.zig");
const unusable_reply = @import("unusable_reply.zig");
const i18n = @import("../../i18n.zig");
const agent_exec = @import("../../agent_tools/exec.zig");
const software_state = @import("../../agent_tools/software_state.zig");
const session_question_answer = @import("session_question_answer.zig");
const ai_loop_store = @import("../loop/store.zig");
const platform_agent_prompt = @import("../../platform/agent_prompt.zig");
const oauth_client = @import("../oauth/client.zig");
const platform_http = @import("../../platform/http_client.zig");
const app_metadata = @import("../../app_metadata.zig");
const http_proxy = @import("../../platform/http_proxy.zig");

const title_log = std.log.scoped(.ai_title);

// Type aliases from ai_chat_protocol
const RequestMessage = ai_chat_protocol.RequestMessage;
const ToolCall = ai_chat_protocol.ToolCall;
const ImageBlock = ai_chat_protocol.ImageBlock;
const ApiResult = ai_chat_protocol.ApiResult;
const ApiUsage = ai_chat_protocol.ApiUsage;
const Role = ai_chat_protocol.Role;
pub const ApiProtocol = ai_chat.ApiProtocol;

pub const OneShotProfile = struct {
    base_url: []const u8,
    api_key: []const u8,
    model: []const u8,
    protocol: ApiProtocol,
    thinking_enabled: bool,
    reasoning_effort: []const u8,
    max_tokens: u32,
};

// ---------------------------------------------------------------------------
// MOVE: worker-thread entry points
// ---------------------------------------------------------------------------

pub fn requestThreadMain(request: *ChatRequest) void {
    const allocator = request.allocator;
    defer ai_chat.deinitMcpTools(allocator);
    defer request.deinit();

    if (request.agent_enabled) {
        const result = runAgentRequest(request) catch |err| blk: {
            if (session_results.requestCancelled(request)) {
                session_results.finishStoppedRequest(request.session);
                return;
            }
            const text = allocator.print("Agent request failed: {}", .{err}) catch return;
            break :blk ApiResult{ .content = text };
        };
        defer result.deinit(allocator);
        if (session_results.requestCancelled(request)) {
            session_results.finishStoppedRequest(request.session);
            return;
        }
        session_results.appendAssistantResult(request.session, result, request.started_ms);
        ai_chat.maybeAutoTitle(request.session);
        return;
    }

    if (request.stream) {
        runChatRequestStreaming(request) catch |err| {
            if (session_results.requestCancelled(request)) {
                session_results.finishStoppedRequest(request.session);
                return;
            }
            const text = allocator.print("AI stream failed: {}", .{err}) catch return;
            defer allocator.free(text);
            session_results.appendAssistantResult(request.session, .{ .content = text }, request.started_ms);
        };
        if (session_results.requestCancelled(request)) {
            session_results.finishStoppedRequest(request.session);
            return;
        }
        ai_chat.maybeAutoTitle(request.session);
        return;
    }

    const result = runChatRequest(request) catch |err| blk: {
        if (session_results.requestCancelled(request)) {
            session_results.finishStoppedRequest(request.session);
            return;
        }
        const text = allocator.print("AI request failed: {}", .{err}) catch return;
        break :blk ApiResult{ .content = text };
    };
    defer result.deinit(allocator);

    if (session_results.requestCancelled(request)) {
        session_results.finishStoppedRequest(request.session);
        return;
    }
    session_results.appendAssistantResult(request.session, result, request.started_ms);
    ai_chat.maybeAutoTitle(request.session);
}

/// Background worker for one title request. Owns `req` and frees it on exit.
pub fn titleThreadMain(req: *ChatRequest) void {
    defer req.deinit();
    const session = req.session;
    const allocator = req.allocator;
    if (session.closing.load(.acquire)) return;

    const result = runChatRequestForMessages(req, req.messages, false) catch |err| {
        title_log.warn("title request failed: {}", .{err});
        return;
    };
    defer result.deinit(allocator);
    if (session.closing.load(.acquire)) return;
    if (result.api_error) {
        const preview = result.content[0..@min(result.content.len, 160)];
        title_log.warn("title request API error: {s}", .{preview});
        return;
    }

    const content = std.mem.trim(u8, result.content, " \t\r\n");
    if (content.len > 0) {
        ai_chat.applyGeneratedTitle(session, result.content);
    } else if (result.reasoning) |reasoning| {
        title_log.warn("title request returned empty content; trying reasoning fallback", .{});
        ai_chat.applyGeneratedTitle(session, reasoning);
    } else {
        title_log.warn("title request returned empty content", .{});
    }
}

/// Background worker for the post-model-switch context summary. Owns `sreq`
/// (and its inner ChatRequest) and frees it on exit. On success, splices the
/// pre-switch transcript into a single "上文摘要" card; on failure, keeps the
/// full raw history.
pub fn summaryThreadMain(sreq: *ai_chat.SummaryRequest) void {
    defer sreq.deinit();
    const session = sreq.req.session;
    const allocator = sreq.req.allocator;
    if (session.closing.load(.acquire)) return;

    const result = runChatRequestForMessages(sreq.req, sreq.req.messages, false) catch {
        ai_chat.failSummaryResult(session);
        return;
    };
    defer result.deinit(allocator);
    if (session.closing.load(.acquire)) return;
    if (result.api_error) {
        ai_chat.failSummaryResult(session);
        return;
    }

    ai_chat.applySummaryResult(session, result.content, sreq.boundary, sreq.fromModel());
}

/// Background worker for one skill-distillation request. Owns `request` and
/// frees it on exit. Distillation is tool-free and never appends a normal
/// assistant message; it stores a preview candidate in Session state.
pub fn distillThreadMain(request: *ChatRequest) void {
    const allocator = request.allocator;
    defer request.deinit();

    const result = runChatRequestForMessages(request, request.messages, false) catch |err| {
        if (session_results.requestCancelled(request)) {
            session_results.finishStoppedRequest(request.session);
            return;
        }
        session_results.failDistillRequest(request.session, err);
        return;
    };
    defer result.deinit(allocator);

    if (session_results.requestCancelled(request)) {
        session_results.finishStoppedRequest(request.session);
        return;
    }

    var candidate = ai_skill_distill.parseCandidateJson(allocator, result.content, "") catch |err| {
        session_results.failDistillRequest(request.session, err);
        return;
    };
    session_results.applyDistillCandidate(request.session, &candidate);
}

/// Background worker for one `$websearch` command. Owns `req`; frees it on exit.
/// Re-fetches the Jina key on this thread, runs the search (snippets only), and
/// appends the formatted results to the transcript.
pub fn webSearchThreadMain(req: *ai_chat.WebSearchRequest) void {
    defer req.deinit();
    const allocator = req.allocator;
    const session = req.session;
    if (session.closing.load(.acquire)) return;

    const key = (web_search.jinaApiKeyAlloc(allocator) catch null) orelse {
        session_results.appendWebSearchResult(session, web_search.errorText(error.MissingApiKey));
        return;
    };
    defer allocator.free(key);

    var route = http_proxy.loadResearch(allocator);
    defer route.deinit(allocator);

    var results = web_search.executeSearch(allocator, req.query, .{
        .engine = .jina,
        .api_key = key,
        .with_content = false,
        .max_results = 10,
        .proxy = route.explicit,
    }) catch |err| {
        const text = web_search.formatErrorText(allocator, err) catch {
            session_results.appendWebSearchResult(session, web_search.errorText(err));
            return;
        };
        defer allocator.free(text);
        session_results.appendWebSearchResult(session, text);
        return;
    };
    defer results.deinit();

    const text = web_search.formatForUser(allocator, req.query, results.items) catch {
        session_results.appendWebSearchResult(session, "Out of memory formatting results.");
        return;
    };
    defer allocator.free(text);
    session_results.appendWebSearchResult(session, text);
}

/// Background worker for one `$webread` command. Owns `req`; frees it on exit.
/// Reuses the Jina key when configured (optional — anonymous read works), reads the
/// target, and appends the formatted content to the transcript.
pub fn webReadThreadMain(req: *ai_chat.WebReadRequest) void {
    defer req.deinit();
    const allocator = req.allocator;
    const session = req.session;
    if (session.closing.load(.acquire)) return;

    const key_opt = web_search.jinaApiKeyAlloc(allocator) catch null;
    defer if (key_opt) |k| allocator.free(k);
    const key = key_opt orelse "";

    var route = http_proxy.loadResearch(allocator);
    defer route.deinit(allocator);

    const cache_dir: ?[]const u8 = if (req.working_dir.len > 0) req.working_dir else null;
    var result = web_read.executeRead(allocator, req.target, .{ .api_key = key, .cache_dir = cache_dir, .proxy = route.explicit }) catch |err| {
        const text = web_read.formatErrorText(allocator, err) catch {
            session_results.appendWebSearchResult(session, web_read.errorText(err));
            return;
        };
        defer allocator.free(text);
        session_results.appendWebSearchResult(session, text);
        return;
    };
    defer result.deinit();

    const text = web_read.formatForUser(allocator, req.target, &result) catch {
        session_results.appendWebSearchResult(session, "Out of memory formatting content.");
        return;
    };
    defer allocator.free(text);
    session_results.appendWebSearchResult(session, text);
}

/// Background worker for one `$pubmed` command. Owns `req`; frees it on exit.
/// Runs the two-call NCBI search and appends the formatted articles to the
/// transcript. Reuses `appendWebSearchResult` (generic local tool message).
pub fn pubMedThreadMain(req: *ai_chat.WebPubMedRequest) void {
    defer req.deinit();
    const allocator = req.allocator;
    const session = req.session;
    if (session.closing.load(.acquire)) return;

    var route = http_proxy.loadResearch(allocator);
    defer route.deinit(allocator);

    var results = pubmed.executeSearch(allocator, req.query, .{ .max_results = 10, .proxy = route.explicit }) catch |err| {
        const text = pubmed.formatErrorText(allocator, err) catch {
            session_results.appendWebSearchResult(session, pubmed.errorText(err));
            return;
        };
        defer allocator.free(text);
        session_results.appendWebSearchResult(session, text);
        return;
    };
    defer results.deinit();

    const text = pubmed.formatForUser(allocator, req.query, results.items) catch {
        session_results.appendWebSearchResult(session, "Out of memory formatting PubMed results.");
        return;
    };
    defer allocator.free(text);
    session_results.appendWebSearchResult(session, text);
}

// ---------------------------------------------------------------------------
// MOVE: agent tool loop
// ---------------------------------------------------------------------------

fn runAgentRequest(request: *ChatRequest) !ApiResult {
    return runAgentRequestWithModel(request, .{ .call = realSubagentModelCall });
}

fn runAgentRequestWithModel(request: *ChatRequest, model: SubagentModel) !ApiResult {
    var transcript: std.ArrayListUnmanaged(RequestMessage) = .empty;
    defer {
        for (transcript.items) |msg| msg.deinit(request.allocator);
        transcript.deinit(request.allocator);
    }

    for (request.messages) |msg| {
        var cloned = try cloneRequestMessage(request.allocator, msg);
        var cloned_owned = true;
        errdefer if (cloned_owned) cloned.deinit(request.allocator);
        try transcript.append(request.allocator, cloned);
        cloned_owned = false;
    }

    var total_usage: ApiUsage = .{};
    var has_usage = false;
    var user_wait_ms: i64 = 0;
    var followup_scheduled = false;
    var nudged = false;
    var asked_for_answer = false;
    var called_tools = false;
    var usage_nudges: u8 = 0;
    // The machine as it was after the last tool call.
    var after: ?Afterwards = null;
    defer if (after) |*found| found.deinit();
    // The model was told to undo something, so look whatever it does next.
    var look_again = false;
    var context: AgentContext = .{};
    while (true) {
        if (session_results.requestCancelled(request)) return error.Canceled;
        const result = try context.call(model, request, transcript.items);
        if (session_results.requestCancelled(request)) {
            result.deinit(request.allocator);
            return error.Canceled;
        }
        if (result.usage) |usage| {
            total_usage.add(usage);
            has_usage = true;
        }
        if (result.tool_calls == null or result.tool_calls.?.len == 0) {
            const empty = !result.api_error and std.mem.trim(u8, result.content, " \t\r\n").len == 0;
            const garbled = !result.api_error and called_tools and unusable_reply.isGarbled(result.content);
            if ((empty or garbled) and !asked_for_answer) {
                asked_for_answer = true;
                std.log.scoped(.agent_loop).info("{s} reply, asking once for the answer", .{if (empty) "empty" else "garbled"});
                errdefer result.deinit(request.allocator);
                try appendObjection(request.allocator, &transcript, unusable_reply.NUDGE);
                result.deinit(request.allocator);
                continue;
            }
            const broken_promise = !followup_scheduled and canScheduleFollowUp(request) and
                followup_promise.promisesFollowUp(result.content) and !hasPendingFollowUp(request);
            if (broken_promise and !nudged) {
                nudged = true;
                errdefer result.deinit(request.allocator);
                try sendReplyBack(request.allocator, &transcript, result, followup_promise.NUDGE);
                result.deinit(request.allocator);
                continue;
            }
            // Only after work that may have changed software, so ordinary turns cost
            // nothing. Also when a follow-up is scheduled: the user may act on this
            // reply. Work whose comparison failed before, for example because the
            // terminal was busy, is compared now, also when this turn called no tool.
            if (comparesSoftware(request) and !result.api_error and (request.session.software.unchecked or look_again) and after == null) {
                const waited_ms = request.session.question_wait_ms;
                after = lookAfterwards(request, transcript.items) catch null;
                user_wait_ms += request.session.question_wait_ms - waited_ms;
                if (session_results.requestCancelled(request)) return error.Canceled;
            }
            const now: ?usage_review.After = if (after) |found| found.state else null;
            const findings: ?usage_review.Findings = if (!result.api_error and (checksUsage(request) or now != null))
                usage_review.review(request.allocator, transcript.items, result.content, now, checksUsage(request)) catch null
            else
                null;
            defer if (findings) |found| found.deinit(request.allocator);
            // Undoing a new default and testing the usage again takes one more.
            const max_nudges = MAX_USAGE_NUDGES + @as(u8, @intFromBool(now != null and now.?.answer.len > 0));
            if (findings) |found| if (usage_nudges < max_nudges) {
                usage_nudges += 1;
                std.log.scoped(.usage_check).info("reply sent back ({d}), untested:\n{s}unreached:\n{s}harmed:\n{s}", .{ usage_nudges, found.untested, found.unreached, found.harmed });
                errdefer result.deinit(request.allocator);
                const nudge = try usage_review.allocNudge(request.allocator, found);
                defer request.allocator.free(nudge);
                try sendReplyBack(request.allocator, &transcript, result, nudge);
                result.deinit(request.allocator);
                continue;
            };
            applySubagentUsage(request, &total_usage, &has_usage);
            var final = result;
            if (now) |state| settleChanges(request.session, state.harms);
            const s = i18n.s();
            const too_long = result.api_error and unusable_reply.isTooLong(result.content);
            if (if (empty) s.ai_end_empty else if (garbled) s.ai_end_garbled else if (too_long) s.ai_end_too_long else null) |text| {
                if (unusable_reply.allocWithNotice(request.allocator, final.content, text)) |content| {
                    request.allocator.free(final.content);
                    final.content = content;
                } else |_| {}
            }
            const software = &request.session.software;
            if (comparesSoftware(request) and !result.api_error and software.unchecked and !software.told and
                !followup_scheduled and !hasPendingFollowUp(request))
            {
                software.told = true;
                if (unusable_reply.allocWithNotice(request.allocator, final.content, s.ai_end_unchecked)) |content| {
                    request.allocator.free(final.content);
                    final.content = content;
                } else |_| {}
            }
            if (broken_promise) {
                if (std.mem.concat(request.allocator, u8, &.{ final.content, followup_promise.NOTICE })) |text| {
                    request.allocator.free(final.content);
                    final.content = text;
                } else |_| {}
            }
            if (findings) |found| {
                std.log.scoped(.usage_check).info("reply shown with a note, untested:\n{s}unreached:\n{s}harmed:\n{s}", .{ found.untested, found.unreached, found.harmed });
                if (usage_review.allocNotice(request.allocator, found)) |notice| {
                    defer request.allocator.free(notice);
                    if (std.mem.concat(request.allocator, u8, &.{ final.content, notice })) |text| {
                        request.allocator.free(final.content);
                        final.content = text;
                    } else |_| {}
                } else |_| {}
            }
            if (has_usage) final.usage = total_usage;
            final.user_wait_ms = user_wait_ms;
            return final;
        }
        errdefer result.deinit(request.allocator);

        if (result.content.len > 0) {
            session_results.appendProgressMessage(request.session, result.content) catch {};
        }

        var assistant_msg = try assistantToolCallMessage(request.allocator, result.content, result.reasoning, result.tool_calls.?);
        var assistant_msg_owned = true;
        errdefer if (assistant_msg_owned) assistant_msg.deinit(request.allocator);
        try transcript.append(request.allocator, assistant_msg);
        assistant_msg_owned = false;

        var mcp_specs_dirty = false;
        for (result.tool_calls.?) |call| {
            if (session_results.requestCancelled(request)) return error.Canceled;
            const progress = try request.session.secret_filter.redactOwned(
                request.allocator,
                try request.allocator.print("running {s} {s}", .{ call.name, call.arguments }),
            );
            defer request.allocator.free(progress);
            // ask_user's question card already shows its arguments: keep the
            // raw call to one row, and keep the time the card waits for the
            // user out of the turn's duration and token rate.
            const asks_user = std.mem.eql(u8, call.name, question_answer.TOOL_NAME);
            session_results.appendProgressMessageCollapsed(request.session, progress, asks_user) catch {};

            // Any tool may ask: an install waits for the user's consent.
            const waited_before_ms = request.session.question_wait_ms;
            request.transcript = transcript.items;
            defer request.transcript = &.{};
            called_tools = true;
            if (after) |*found| {
                look_again = found.state.harms.len > 0;
                found.deinit();
            }
            after = null;
            const tool_result = executeToolCall(request, call) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                // One tool that cannot do its work must not end the conversation.
                else => try request.allocator.print("Tool {s} failed: {s}. Nothing more is known; try another way.", .{ call.name, @errorName(err) }),
            };
            defer request.allocator.free(tool_result);
            user_wait_ms += request.session.question_wait_ms - waited_before_ms;
            if (session_results.requestCancelled(request)) return error.Canceled;
            if (std.mem.eql(u8, call.name, "skill_info")) {
                session_results.appendReplayableToolMessage(request.session, call.id, call.name, tool_result) catch {};
            } else {
                session_results.attachToolReplay(request.session, progress, call.name, call.arguments, tool_result) catch {};
            }
            if (std.mem.eql(u8, call.name, "continue_later") and std.mem.startsWith(u8, tool_result, "Scheduled ")) followup_scheduled = true;
            if (std.mem.eql(u8, call.name, "mcp_activate")) mcp_specs_dirty = true;

            var tool_msg = try requestMessageWithClonedFields(request.allocator, .tool, tool_result, null, call.id, null, null);
            var tool_msg_owned = true;
            errdefer if (tool_msg_owned) tool_msg.deinit(request.allocator);
            try transcript.append(request.allocator, tool_msg);
            tool_msg_owned = false;
        }
        if (mcp_specs_dirty) ai_chat.refreshRequestMcpTools(request);
        result.deinit(request.allocator);
    }
}

/// How often a reply goes back for untested usage before the user gets it
/// with a note.
const MAX_USAGE_NUDGES = 2;

const Afterwards = struct {
    arena: std.heap.ArenaAllocator,
    state: usage_review.After,

    fn deinit(self: *Afterwards) void {
        self.arena.deinit();
    }
};

/// Compares the machine with how it was before the work, and asks the user
/// when a name now starts another program. Null when nothing was noted before.
fn lookAfterwards(request: *ChatRequest, messages: []const RequestMessage) !?Afterwards {
    const software = &request.session.software;
    if (software.hosts.items.len == 0) return null;
    var arena_state = std.heap.ArenaAllocator.init(request.allocator);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    var tool_ctx = toolContextFromRequest(request);
    const sweep = try agent_exec.sweepSoftware(&tool_ctx, arena, try usage_review.mentionedWords(arena, messages));
    request.tool_snapshot = tool_ctx.tool_snapshot;
    if (!sweep.missed) software.compared();
    if (!sweep.finished) {
        arena_state.deinit();
        return null;
    }
    const state = try decideChanges(&tool_ctx, arena, request.session.allocator, software, sweep);
    return .{ .arena = arena_state, .state = state };
}

/// Leaves out what the user knows already and asks about new defaults, once
/// for each name.
fn decideChanges(
    tool_ctx: *const ai_chat_types.ToolContext,
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    software: *software_state.State,
    sweep: existing_copies.Sweep,
) !usage_review.After {
    var kept: std.ArrayListUnmanaged(usage_review.Harm) = .empty;
    var new_defaults: std.ArrayListUnmanaged(usage_review.Harm) = .empty;
    var refused = false;
    for (sweep.harms) |harm| {
        if (software.isSettled(try changeKey(arena, harm))) continue;
        if (harm.kind != .default) {
            try kept.append(arena, harm);
        } else if (software.isRefused(harm.what)) {
            refused = true;
            try kept.append(arena, harm);
        } else try new_defaults.append(arena, harm);
    }
    var said: []const u8 = "";
    if (new_defaults.items.len > 0) {
        const options = existing_copies.questionOptions();
        const answer = tool_ctx.askUser(try existing_copies.allocQuestion(arena, new_defaults.items), &options);
        const agreed = existing_copies.agreed(answer);
        std.log.scoped(.usage_check).info("asked about {d} new defaults, kept={}", .{ new_defaults.items.len, agreed });
        if (agreed) {
            for (new_defaults.items) |harm| try software.settle(gpa, try changeKey(arena, harm));
        } else {
            refused = true;
            if (answer == .custom) said = try arena.dupe(u8, answer.custom);
            for (new_defaults.items) |harm| try software.refuse(gpa, harm.what);
            try kept.appendSlice(arena, new_defaults.items);
        }
    }
    return .{
        .new_programs = sweep.new_programs,
        .harms = kept.items,
        .answer = if (!refused) "" else if (said.len > 0) said else "Start what I had before.",
    };
}

fn changeKey(arena: std.mem.Allocator, harm: usage_review.Harm) ![]const u8 {
    return arena.print("{t} {s} {s}", .{ harm.kind, harm.what, harm.now });
}

/// The user sees the reply and its notes now, so the next one need not repeat
/// them.
fn settleChanges(session: *Session, harms: []const usage_review.Harm) void {
    var arena_state = std.heap.ArenaAllocator.init(session.allocator);
    defer arena_state.deinit();
    for (harms) |harm| session.software.settle(session.allocator, changeKey(arena_state.allocator(), harm) catch return) catch return;
}

/// Whether changes to the user's software are looked for and asked about.
fn comparesSoftware(request: *const ChatRequest) bool {
    return request.toolset == .full and ai_chat.currentAgentSettings().install_check;
}

fn checksUsage(request: *const ChatRequest) bool {
    return request.usage_check and request.toolset == .full and
        !first_party_tools.isDisabledName(request.disabled_first_party_tools, usage_review.TOOL_NAME);
}

/// Continues the loop with the model's reply and WispTerm's objection to it.
/// The user sees neither.
fn sendReplyBack(allocator: std.mem.Allocator, transcript: *std.ArrayListUnmanaged(RequestMessage), result: ApiResult, objection: []const u8) !void {
    var said = try requestMessageWithClonedFields(allocator, .assistant, result.content, result.reasoning, null, null, null);
    transcript.append(allocator, said) catch |err| {
        said.deinit(allocator);
        return err;
    };
    try appendObjection(allocator, transcript, objection);
}

fn appendObjection(allocator: std.mem.Allocator, transcript: *std.ArrayListUnmanaged(RequestMessage), objection: []const u8) !void {
    var nudge = try requestMessageWithClonedFields(allocator, .user, objection, null, null, null, null);
    transcript.append(allocator, nudge) catch |err| {
        nudge.deinit(allocator);
        return err;
    };
}

fn canScheduleFollowUp(request: *const ChatRequest) bool {
    return request.schedule_session_id.len > 0 and ai_loop_store.active() != null and
        !first_party_tools.isDisabledName(request.disabled_first_party_tools, "continue_later");
}

/// A follow-up from an earlier turn may still be waiting; then the promise holds.
fn hasPendingFollowUp(request: *const ChatRequest) bool {
    const store = ai_loop_store.active() orelse return false;
    for ([_]ai_loop_store.TaskKind{ .loop, .watch }) |kind| {
        const views = store.snapshotForSession(request.allocator, request.schedule_session_id, kind) catch return true;
        defer ai_loop_store.freeSnapshot(request.allocator, views);
        if (views.len > 0) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Subagent: nested research agent loop (the `subagent` tool)
// ---------------------------------------------------------------------------

/// Model-call seam so tests can stub the network round-trip.
pub const SubagentModel = struct {
    ctx: ?*anyopaque = null,
    call: *const fn (ctx: ?*anyopaque, request: *const ChatRequest, messages: []const RequestMessage) anyerror!ApiResult,
};

/// Both agent loops own their transcript. Retry only an explicit context
/// rejection, once per turn, and only when we can send less tool text.
/// Executed tools are never dispatched again by the retry.
const AgentContext = struct {
    budget: usize = tool_replay.LIVE_RESULT_BYTES,
    const reduced_budget = 32 * 1024;

    fn call(self: *AgentContext, model: SubagentModel, request: *const ChatRequest, messages: []RequestMessage) !ApiResult {
        const a = request.allocator;
        _ = try tool_replay.boundLiveResults(a, messages, self.budget);
        const result = try model.call(model.ctx, request, messages);
        if (!result.api_error or self.budget == reduced_budget or session_results.requestCancelled(request)) return result;
        if (!unusable_reply.isTooLong(result.content)) return result;

        const reduced = tool_replay.boundLiveResults(a, messages, reduced_budget) catch |err| {
            result.deinit(a);
            return err;
        };
        if (!reduced) return result;
        result.deinit(a);
        self.budget = reduced_budget;
        return model.call(model.ctx, request, messages);
    }
};

fn realSubagentModelCall(_: ?*anyopaque, request: *const ChatRequest, messages: []const RequestMessage) anyerror!ApiResult {
    return runChatRequestForMessages(request, messages, request.agent_enabled);
}

fn subagentToolCall(request: *ChatRequest, call: ToolCall) anyerror![]u8 {
    const args = tool_args.parse(request.allocator, call.arguments) orelse
        return request.allocator.dupe(u8, "Invalid tool arguments");
    defer args.deinit();
    const task = tool_args.string(args.value, "task") orelse
        return request.allocator.dupe(u8, "Missing task");
    if (std.mem.trim(u8, task, " \t\r\n").len == 0)
        return request.allocator.dupe(u8, "Missing task");
    return runSubagentTaskWithModel(request, task, .{ .call = realSubagentModelCall });
}

fn subagentRequest(request: *const ChatRequest) ChatRequest {
    // Stack-local derived request: shares the parent's session (cancellation),
    // tool host/snapshot, and settings; overrides prompt/toolset/credentials.
    // Never deinit it — every pointer is borrowed from the parent or static.
    var sub_request = request.*;
    sub_request.messages = &.{};
    sub_request.agent_enabled = true;
    sub_request.system_prompt = @constCast(platform_agent_prompt.subagentSystemPrompt);
    sub_request.stream = false;
    sub_request.memory_enabled = false;
    sub_request.copilot = false;
    sub_request.toolset = .subagent;
    if (request.subagent_profile) |profile| {
        sub_request.base_url = profile.base_url;
        sub_request.api_key = profile.api_key;
        sub_request.model = profile.model;
        sub_request.protocol = profile.protocol;
        sub_request.thinking_enabled = profile.thinking_enabled;
        sub_request.reasoning_effort = profile.reasoning_effort;
        sub_request.max_tokens = profile.max_tokens;
    }
    return sub_request;
}

/// A specialized subagent for one webread. Use the same profile and usage
/// accounting as a research task, with no tool schema or dispatch loop.
const WebReader = struct {
    parent: *ChatRequest,
    model: SubagentModel = .{ .call = realSubagentModelCall },
    step: usize = 0,

    pub fn read(self: *WebReader, prompt: []u8) ![]u8 {
        const parent = self.parent;
        if (session_results.requestCancelled(parent)) return error.Canceled;
        const a = parent.allocator;
        var req = subagentRequest(parent);
        req.system_prompt = @constCast(webread_summary.system_prompt);
        req.agent_enabled = false;
        req.tool_host = null;
        req.tool_snapshot = null;
        req.max_tokens = if (req.max_tokens == 0) 2048 else @min(req.max_tokens, 2048);
        var messages = [_]RequestMessage{.{ .role = .user, .content = prompt }};
        self.step += 1;
        var buf: [80]u8 = undefined;
        const progress = std.fmt.bufPrint(&buf, "subagent: webread analysis ({d})", .{self.step}) catch unreachable;
        session_results.appendProgressMessage(parent.session, progress) catch {};
        const result = try self.model.call(self.model.ctx, &req, &messages);
        defer result.deinit(a);
        if (result.usage) |usage| {
            parent.subagent_usage.add(usage);
            parent.subagent_usage_present = true;
        }
        if (session_results.requestCancelled(parent)) return error.Canceled;
        if (result.api_error or result.tool_calls != null) return error.ReaderModelFailed;
        return a.dupe(u8, result.content);
    }
};

fn analyzeWebRead(request: *ChatRequest, call: ToolCall, document: []u8, reader: *WebReader) ![]u8 {
    const a = request.allocator;
    const masked = try request.session.secret_filter.redactOwned(a, document);
    defer a.free(masked);
    const args = tool_args.parse(a, call.arguments) orelse return a.dupe(u8, "Invalid webread arguments");
    defer args.deinit();
    const raw_focus = try request.session.secret_filter.redactAlloc(a, tool_args.string(args.value, "focus") orelse "");
    const focus = @import("../../agent_tools/profile_guard.zig").maskOwned(a, raw_focus) catch |err| switch (err) {
        error.SavedSecretsUnreadable => return a.dupe(u8, "Webread analysis withheld because saved profiles could not be checked."),
        else => return err,
    };
    defer a.free(focus);
    const report = webread_summary.analyze(a, masked, focus, reader) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => return a.print("Webread analysis failed ({s}). No source text was returned.", .{@errorName(err)}),
    };
    return tool_output.truncateOwned(a, ai_chat.currentAgentSettings(), report);
}

pub fn runSubagentTaskWithModel(request: *ChatRequest, task: []const u8, model: SubagentModel) anyerror![]u8 {
    const allocator = request.allocator;
    const sub_request = subagentRequest(request);

    var transcript: std.ArrayListUnmanaged(RequestMessage) = .empty;
    defer {
        for (transcript.items) |msg| msg.deinit(allocator);
        transcript.deinit(allocator);
    }
    {
        var user_msg = try requestMessageWithClonedFields(allocator, .user, task, null, null, null, null);
        var owned = true;
        errdefer if (owned) user_msg.deinit(allocator);
        try transcript.append(allocator, user_msg);
        owned = false;
    }

    var sub_usage: ApiUsage = .{};
    var has_sub_usage = false;
    var rounds: usize = 0;
    var context: AgentContext = .{};
    while (true) {
        if (session_results.requestCancelled(request)) return error.Canceled;
        const result = try context.call(model, &sub_request, transcript.items);
        rounds += 1;
        if (session_results.requestCancelled(request)) {
            result.deinit(allocator);
            return error.Canceled;
        }
        if (result.usage) |usage| {
            sub_usage.add(usage);
            has_sub_usage = true;
        }
        if (result.tool_calls == null or result.tool_calls.?.len == 0) {
            if (result.reasoning) |reasoning| allocator.free(reasoning);
            if (result.tool_calls) |calls| allocator.free(calls);
            if (has_sub_usage) {
                request.subagent_usage.add(sub_usage);
                request.subagent_usage_present = true;
            }
            const done = allocator.print("subagent: done ({d} rounds, {d} tokens)", .{ rounds, sub_usage.total_tokens }) catch null;
            if (done) |text| {
                defer allocator.free(text);
                session_results.appendProgressMessage(request.session, text) catch {};
            }
            return tool_output.truncateOwned(allocator, ai_chat.currentAgentSettings(), result.content);
        }
        errdefer result.deinit(allocator);

        var assistant_msg = try assistantToolCallMessage(allocator, result.content, result.reasoning, result.tool_calls.?);
        var assistant_msg_owned = true;
        errdefer if (assistant_msg_owned) assistant_msg.deinit(allocator);
        try transcript.append(allocator, assistant_msg);
        assistant_msg_owned = false;

        for (result.tool_calls.?) |tool_call| {
            if (session_results.requestCancelled(request)) return error.Canceled;
            const progress = try allocator.print("subagent: running {s}", .{tool_call.name});
            defer allocator.free(progress);
            session_results.appendProgressMessage(request.session, progress) catch {};

            // Allow-list first: a nested `subagent` (or any exec/write tool)
            // never reaches the dispatcher.
            const tool_result = if (!ai_chat_protocol.subagentToolAllowed(tool_call.name))
                try allocator.dupe(u8, "Tool not available in subagent.")
            else
                try executeToolCall(request, tool_call);
            defer allocator.free(tool_result);
            if (session_results.requestCancelled(request)) return error.Canceled;

            var tool_msg = try requestMessageWithClonedFields(allocator, .tool, tool_result, null, tool_call.id, null, null);
            var tool_msg_owned = true;
            errdefer if (tool_msg_owned) tool_msg.deinit(allocator);
            try transcript.append(allocator, tool_msg);
            tool_msg_owned = false;
        }
        result.deinit(allocator);
    }
}

fn applySubagentUsage(request: *const ChatRequest, total_usage: *ApiUsage, has_usage: *bool) void {
    if (!request.subagent_usage_present) return;
    total_usage.add(request.subagent_usage);
    has_usage.* = true;
}

// ---------------------------------------------------------------------------
// MOVE: network / HTTP calls
// ---------------------------------------------------------------------------

fn runChatRequest(request: *const ChatRequest) !ApiResult {
    return runChatRequestForMessages(request, request.messages, request.agent_enabled);
}

pub fn runOneShotPrompt(allocator: std.mem.Allocator, profile: OneShotProfile, system_prompt: []const u8, user_prompt: []const u8) ![]u8 {
    const thinking = if (profile.thinking_enabled) ai_chat.DEFAULT_THINKING else "disabled";
    const session = try Session.initWithVision(
        allocator,
        "One shot",
        profile.base_url,
        profile.api_key,
        profile.model,
        profile.protocol.name(),
        system_prompt,
        thinking,
        profile.reasoning_effort,
        "false",
        "false",
        ai_chat.DEFAULT_VISION,
    );
    defer session.deinit();

    const base_url = try allocator.dupe(u8, profile.base_url);
    defer allocator.free(base_url);
    const api_key = try allocator.dupe(u8, profile.api_key);
    defer allocator.free(api_key);
    const model = try allocator.dupe(u8, profile.model);
    defer allocator.free(model);
    const system_prompt_copy = try allocator.dupe(u8, system_prompt);
    defer allocator.free(system_prompt_copy);
    const reasoning_effort = try allocator.dupe(u8, profile.reasoning_effort);
    defer allocator.free(reasoning_effort);

    const messages = try allocator.alloc(RequestMessage, 1);
    errdefer allocator.free(messages);
    messages[0] = try requestMessageWithClonedFields(allocator, .user, user_prompt, null, null, null, null);
    defer {
        messages[0].deinit(allocator);
        allocator.free(messages);
    }

    const request = ChatRequest{
        .allocator = allocator,
        .session = session,
        .base_url = base_url,
        .api_key = api_key,
        .model = model,
        .protocol = oneShotRequestProtocol(session),
        .system_prompt = system_prompt_copy,
        .messages = messages,
        .thinking_enabled = profile.thinking_enabled,
        .reasoning_effort = reasoning_effort,
        .stream = false,
        .max_tokens = profile.max_tokens,
        .agent_enabled = false,
        .tool_host = null,
        .tool_snapshot = null,
        .started_ms = app_io.milliTimestamp(),
    };

    const result = try runChatRequestForMessages(&request, messages, false);
    defer result.deinit(allocator);
    return allocator.dupe(u8, result.content);
}

fn oneShotRequestProtocol(session: *const Session) ApiProtocol {
    return session.protocol;
}

const PreparedCall = struct {
    access: oauth_client.Access,
    bearer: []u8,
    user_agent: ?[]u8 = null,
    extra: [6]std.http.Header = undefined,
    extra_len: usize = 0,
    omit_authorization: bool = false,

    fn deinit(self: *PreparedCall, allocator: std.mem.Allocator) void {
        allocator.free(self.bearer);
        if (self.user_agent) |user_agent| allocator.free(user_agent);
        self.access.deinit(allocator);
    }
};

fn prepareCall(request: *const ChatRequest) !PreparedCall {
    const allocator = request.allocator;
    const access = oauth_client.resolve(allocator, request.protocol, request.api_key) catch |err| switch (err) {
        error.NotSignedIn, error.RefreshFailed => return err,
        else => return error.RefreshFailed,
    };
    errdefer access.deinit(allocator);
    const bearer = try allocator.print("Bearer {s}", .{access.token});
    errdefer allocator.free(bearer);
    var prepared = PreparedCall{ .access = access, .bearer = bearer };
    switch (ai_chat_protocol.wireProtocol(request.protocol, request.model)) {
        .anthropic => {
            prepared.omit_authorization = true;
            prepared.extra[0] = .{ .name = "x-api-key", .value = access.token };
            prepared.extra[1] = .{ .name = "anthropic-version", .value = "2023-06-01" };
            prepared.extra_len = 2;
        },
        .kimi => {
            prepared.extra[0] = .{ .name = "anthropic-version", .value = "2023-06-01" };
            prepared.extra_len = 1;
        },
        .codex => {
            prepared.extra[0] = .{ .name = "chatgpt-account-id", .value = access.account_id };
            prepared.extra[1] = .{ .name = "originator", .value = "wispterm" };
            prepared.extra_len = 2;
        },
        else => {},
    }
    if (ai_chat_protocol.needsOpenCodeSession(request.protocol, request.base_url)) {
        const session_id = if (request.schedule_session_id.len > 0) request.schedule_session_id else "wispterm";
        prepared.extra[prepared.extra_len] = .{ .name = "x-opencode-session", .value = session_id };
        prepared.extra_len += 1;
        prepared.user_agent = try allocator.print("wispterm/{s}", .{app_metadata.version});
    }
    return prepared;
}

fn authFailureResult(allocator: std.mem.Allocator, err: anyerror) !ApiResult {
    return .{
        .content = try allocator.dupe(u8, oauth_client.failureText(err)),
        .api_error = true,
    };
}

fn providerHeaders(prepared: *const PreparedCall, out: []platform_http.Header) usize {
    var n: usize = 0;
    if (n >= out.len) return n;
    out[n] = .{ .name = "Content-Type", .value = "application/json" };
    n += 1;
    if (!prepared.omit_authorization and n < out.len) {
        out[n] = .{ .name = "Authorization", .value = prepared.bearer };
        n += 1;
    }
    for (prepared.extra[0..prepared.extra_len]) |header| {
        if (n >= out.len) break;
        out[n] = header;
        n += 1;
    }
    if (prepared.user_agent) |user_agent| {
        if (n < out.len) {
            out[n] = .{ .name = "User-Agent", .value = user_agent };
            n += 1;
        }
    }
    return n;
}

fn postViaProxy(
    allocator: std.mem.Allocator,
    endpoint: []const u8,
    body: []const u8,
    prepared: *const PreparedCall,
    explicit_proxy: ?[]const u8,
) !platform_http.Response {
    var headers: [12]platform_http.Header = undefined;
    const n = providerHeaders(prepared, &headers);
    return platform_http.fetch(allocator, .{
        .method = .POST,
        .url = endpoint,
        .headers = headers[0..n],
        .body = body,
        .timeout_ms = 120_000,
        .proxy = explicit_proxy,
    });
}

fn runChatRequestForMessages(request: *const ChatRequest, messages: []const RequestMessage, include_tools: bool) !ApiResult {
    if (session_results.requestCancelled(request)) return error.Canceled;
    const allocator = request.allocator;
    var prepared = prepareCall(request) catch |err| return authFailureResult(allocator, err);
    defer prepared.deinit(allocator);
    const endpoint = try ai_chat_protocol.apiEndpointForModel(allocator, request.base_url, request.protocol, request.model);
    defer allocator.free(endpoint);

    const body = try buildRequestJsonForMessages(allocator, request, messages, include_tools);
    defer allocator.free(body);

    var route = http_proxy.load(allocator);
    defer route.deinit(allocator);
    if (route.enabled) {
        const response = postViaProxy(allocator, endpoint, body, &prepared, route.explicit) catch |err| return networkFailureResult(allocator, endpoint, err);
        defer allocator.free(response.body);
        if (session_results.requestCancelled(request)) return error.Canceled;
        if (response.status != 200) {
            const trimmed = std.mem.trim(u8, response.body, " \t\r\n");
            if (trimmed.len > 0) return ApiResult{ .content = try allocator.dupe(u8, trimmed), .api_error = true };
            return ApiResult{ .content = try allocator.print("HTTP {d}", .{response.status}), .api_error = true };
        }
        return if (request.stream)
            ai_chat_protocol.parseApiStreamResponse(allocator, response.body)
        else
            ai_chat_protocol.parseApiResponse(allocator, response.body, ai_chat_protocol.wireProtocol(request.protocol, request.model));
    }

    var client: std.http.Client = .{
        .io = app_io.io(),
        .allocator = allocator,
        .write_buffer_size = 16384,
    };
    defer client.deinit();

    var resp_buf: std.Io.Writer.Allocating = .init(allocator);
    defer resp_buf.deinit();

    const result = client.fetch(.{
        .location = .{ .url = endpoint },
        .method = .POST,
        .payload = body,
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .authorization = if (prepared.omit_authorization) .omit else .{ .override = prepared.bearer },
            .user_agent = if (prepared.user_agent) |user_agent| .{ .override = user_agent } else .default,
        },
        .extra_headers = prepared.extra[0..prepared.extra_len],
        .response_writer = &resp_buf.writer,
    }) catch |err| return networkFailureResult(allocator, endpoint, err);
    if (session_results.requestCancelled(request)) return error.Canceled;

    var resp_list = resp_buf.toArrayList();
    defer resp_list.deinit(allocator);

    if (result.status != .ok) {
        const trimmed = std.mem.trim(u8, resp_list.items, " \t\r\n");
        if (trimmed.len > 0) return ApiResult{ .content = try allocator.dupe(u8, trimmed), .api_error = true };
        return ApiResult{ .content = try allocator.print("HTTP {d}", .{@backingInt(result.status)}), .api_error = true };
    }

    return if (request.stream)
        ai_chat_protocol.parseApiStreamResponse(allocator, resp_list.items)
    else
        ai_chat_protocol.parseApiResponse(allocator, resp_list.items, ai_chat_protocol.wireProtocol(request.protocol, request.model));
}

fn runChatRequestStreaming(request: *const ChatRequest) !void {
    if (session_results.requestCancelled(request)) return error.Canceled;
    const allocator = request.allocator;
    var prepared = prepareCall(request) catch |err| {
        const text = oauth_client.failureText(err);
        session_results.failAssistantStream(request.session, null, text);
        return;
    };
    defer prepared.deinit(allocator);
    const endpoint = try ai_chat_protocol.apiEndpointForModel(allocator, request.base_url, request.protocol, request.model);
    defer allocator.free(endpoint);

    const body = try buildRequestJson(allocator, request);
    defer allocator.free(body);

    var route = http_proxy.load(allocator);
    defer route.deinit(allocator);
    if (route.enabled) {
        const response = postViaProxy(allocator, endpoint, body, &prepared, route.explicit) catch |err| {
            try failStreamNetworkRequest(request, endpoint, "open request", err);
            return;
        };
        defer allocator.free(response.body);
        if (session_results.requestCancelled(request)) return error.Canceled;
        if (response.status != 200) {
            const trimmed = std.mem.trim(u8, response.body, " \t\r\n");
            if (trimmed.len > 0) {
                session_results.failAssistantStream(request.session, null, trimmed);
            } else {
                const msg = try allocator.print("HTTP {d}", .{response.status});
                defer allocator.free(msg);
                session_results.failAssistantStream(request.session, null, msg);
            }
            return;
        }
        const message_idx = try session_results.beginAssistantStream(request.session);
        var usage: ?ApiUsage = null;
        var first_token_ms: i64 = 0;
        var lines = std.mem.splitScalar(u8, response.body, '\n');
        while (lines.next()) |line_raw| {
            if (session_results.requestCancelled(request)) return error.Canceled;
            const line = std.mem.trimEnd(u8, line_raw, "\r");
            if (try session_results.applyApiStreamLineToSession(allocator, request.session, message_idx, line, &usage, &first_token_ms)) break;
        }
        session_results.finishAssistantStream(request.session, message_idx, request.started_ms, first_token_ms, usage);
        return;
    }

    var client: std.http.Client = .{
        .io = app_io.io(),
        .allocator = allocator,
        .write_buffer_size = 16384,
    };
    defer client.deinit();

    const uri = try std.Uri.parse(endpoint);
    var req = client.request(.POST, uri, .{
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .authorization = if (prepared.omit_authorization) .omit else .{ .override = prepared.bearer },
            .user_agent = if (prepared.user_agent) |user_agent| .{ .override = user_agent } else .default,
        },
        .extra_headers = prepared.extra[0..prepared.extra_len],
        .keep_alive = false,
    }) catch |err| {
        try failStreamNetworkRequest(request, endpoint, "open request", err);
        return;
    };
    defer req.deinit();

    req.sendBodyComplete(body) catch |err| {
        try failStreamNetworkRequest(request, endpoint, "send request", err);
        return;
    };

    var redirect_buffer: [8 * 1024]u8 = undefined;
    var response = req.receiveHead(&redirect_buffer) catch |err| {
        try failStreamNetworkRequest(request, endpoint, "receive response", err);
        return;
    };
    if (session_results.requestCancelled(request)) return error.Canceled;
    var transfer_buffer: [16 * 1024]u8 = undefined;
    const reader = response.reader(&transfer_buffer);

    if (response.head.status != .ok) {
        var err_buf: std.Io.Writer.Allocating = .init(allocator);
        defer err_buf.deinit();
        _ = reader.streamRemaining(&err_buf.writer) catch {};
        var err_list = err_buf.toArrayList();
        defer err_list.deinit(allocator);
        const trimmed = std.mem.trim(u8, err_list.items, " \t\r\n");
        if (trimmed.len > 0) {
            session_results.failAssistantStream(request.session, null, trimmed);
        } else {
            const msg = try allocator.print("HTTP {d}", .{@backingInt(response.head.status)});
            defer allocator.free(msg);
            session_results.failAssistantStream(request.session, null, msg);
        }
        return;
    }

    const message_idx = try session_results.beginAssistantStream(request.session);
    var usage: ?ApiUsage = null;
    var first_token_ms: i64 = 0;
    while (true) {
        if (session_results.requestCancelled(request)) return error.Canceled;
        const line = reader.takeDelimiter('\n') catch |err| {
            if (session_results.requestCancelled(request)) return error.Canceled;
            const msg = allocator.print("Stream read failed: {}", .{err}) catch return err;
            defer allocator.free(msg);
            session_results.failAssistantStream(request.session, message_idx, msg);
            return;
        } orelse break;

        if (session_results.requestCancelled(request)) return error.Canceled;
        if (try session_results.applyApiStreamLineToSession(allocator, request.session, message_idx, line, &usage, &first_token_ms)) break;
    }
    session_results.finishAssistantStream(request.session, message_idx, request.started_ms, first_token_ms, usage);
}

fn networkFailureResult(allocator: std.mem.Allocator, endpoint: []const u8, err: anyerror) !ApiResult {
    return .{
        .content = try allocator.print(
            "HTTP request failed before response: {s} ({s})",
            .{ @errorName(err), endpoint },
        ),
        .api_error = true,
    };
}

fn failStreamNetworkRequest(request: *const ChatRequest, endpoint: []const u8, stage: []const u8, err: anyerror) !void {
    const msg = try request.allocator.print(
        "HTTP stream {s} failed before response: {s} ({s})",
        .{ stage, @errorName(err), endpoint },
    );
    defer request.allocator.free(msg);
    session_results.failAssistantStream(request.session, null, msg);
}

// ---------------------------------------------------------------------------
// MOVE: request-JSON serialization
// ---------------------------------------------------------------------------

pub fn buildRequestJson(allocator: std.mem.Allocator, request: *const ChatRequest) ![]u8 {
    return ai_chat_protocol.buildRequestJson(allocator, request.toParams(), request.messages, request.agent_enabled);
}

pub fn buildRequestJsonForMessages(allocator: std.mem.Allocator, request: *const ChatRequest, messages: []const RequestMessage, include_tools: bool) ![]u8 {
    return ai_chat_protocol.buildRequestJson(allocator, request.toParams(), messages, include_tools);
}

// ---------------------------------------------------------------------------
// MOVE: request-message cloning
// ---------------------------------------------------------------------------

fn cloneRequestMessage(allocator: std.mem.Allocator, msg: RequestMessage) !RequestMessage {
    return requestMessageWithClonedFields(allocator, msg.role, msg.content, msg.reasoning, msg.tool_call_id, msg.tool_calls, msg.images);
}

fn cloneToolCalls(allocator: std.mem.Allocator, calls: []const ToolCall) ![]ToolCall {
    const out = try allocator.alloc(ToolCall, calls.len);
    errdefer allocator.free(out);
    var written: usize = 0;
    errdefer {
        for (out[0..written]) |call| call.deinit(allocator);
    }
    for (calls, 0..) |call, i| {
        {
            const id = try allocator.dupe(u8, call.id);
            errdefer allocator.free(id);
            const name = try allocator.dupe(u8, call.name);
            errdefer allocator.free(name);
            const arguments = try allocator.dupe(u8, call.arguments);
            errdefer allocator.free(arguments);
            out[i] = .{
                .id = id,
                .name = name,
                .arguments = arguments,
            };
        }
        written += 1;
    }
    return out;
}

fn assistantToolCallMessage(allocator: std.mem.Allocator, content: []const u8, reasoning: ?[]const u8, calls: []const ToolCall) !RequestMessage {
    return requestMessageWithClonedFields(allocator, .assistant, content, reasoning, null, calls, null);
}

pub fn requestMessageWithClonedFields(
    allocator: std.mem.Allocator,
    role: Role,
    content: []const u8,
    reasoning: ?[]const u8,
    tool_call_id: ?[]const u8,
    tool_calls: ?[]const ToolCall,
    images: ?[]const ImageBlock,
) !RequestMessage {
    const content_copy = try allocator.dupe(u8, content);
    errdefer allocator.free(content_copy);

    var reasoning_copy: ?[]u8 = null;
    errdefer if (reasoning_copy) |text| allocator.free(text);
    if (reasoning) |text| reasoning_copy = try allocator.dupe(u8, text);

    var tool_call_id_copy: ?[]u8 = null;
    errdefer if (tool_call_id_copy) |id| allocator.free(id);
    if (tool_call_id) |id| tool_call_id_copy = try allocator.dupe(u8, id);

    var tool_calls_copy: ?[]ToolCall = null;
    errdefer if (tool_calls_copy) |calls| {
        for (calls) |call| call.deinit(allocator);
        allocator.free(calls);
    };
    if (tool_calls) |calls| tool_calls_copy = try cloneToolCalls(allocator, calls);

    const images_copy = try ai_chat_protocol.cloneImageBlocks(allocator, images);
    errdefer if (images_copy) |imgs| {
        for (imgs) |img| img.deinit(allocator);
        allocator.free(imgs);
    };

    return .{
        .role = role,
        .content = content_copy,
        .reasoning = reasoning_copy,
        .tool_call_id = tool_call_id_copy,
        .tool_calls = tool_calls_copy,
        .images = images_copy,
    };
}

/// Assistant message holding one earlier tool call; its result follows as a
/// `.tool` message with the same id.
pub fn toolCallRequestMessage(allocator: std.mem.Allocator, id: []const u8, name: []const u8, args: []const u8) !RequestMessage {
    const content = try allocator.dupe(u8, "");
    errdefer allocator.free(content);

    const calls = try allocator.alloc(ToolCall, 1);
    errdefer allocator.free(calls);

    {
        const id_copy = try allocator.dupe(u8, id);
        errdefer allocator.free(id_copy);
        const name_copy = try allocator.dupe(u8, name);
        errdefer allocator.free(name_copy);
        const arguments = try allocator.dupe(u8, args);
        errdefer allocator.free(arguments);

        calls[0] = .{
            .id = id_copy,
            .name = name_copy,
            .arguments = arguments,
        };
    }

    return .{
        .role = .assistant,
        .content = content,
        .tool_calls = calls,
    };
}

// ---------------------------------------------------------------------------
// MOVE: ToolContext seam adapters — bridge Session into the leaf tool module
// ---------------------------------------------------------------------------

fn toolApprove(ctx: *anyopaque, tool: []const u8, command: []const u8, reason: []const u8) bool {
    const session: *Session = @ptrCast(@alignCast(ctx));
    return session.requestApproval(tool, command, reason);
}

fn toolCancelled(ctx: *anyopaque) bool {
    const session: *Session = @ptrCast(@alignCast(ctx));
    return session_results.sessionCancelled(session);
}

fn toolNote(ctx: *anyopaque, text: []const u8) void {
    const session: *Session = @ptrCast(@alignCast(ctx));
    const masked = session.secret_filter.redactAlloc(session.allocator, text) catch return;
    defer session.allocator.free(masked);
    session.appendLocalToolMessage(masked);
}

fn toolProgress(ctx: *anyopaque, text: []const u8) void {
    const session: *Session = @ptrCast(@alignCast(ctx));
    const masked = session.secret_filter.redactAlloc(session.allocator, text) catch return;
    defer session.allocator.free(masked);
    session_results.appendProgressMessage(session, masked) catch {};
}

fn toolAsk(ctx: *anyopaque, question: []const u8, options: []const ai_chat_types.QuestionOption) ai_chat_types.AskResult {
    const session: *Session = @ptrCast(@alignCast(ctx));
    const result = session.askUser(question, options);
    session_question_answer.appendSummary(session, question, options, result);
    return result;
}

fn toolScheduleContinuation(
    _: *anyopaque,
    schedule: ai_chat_types.ScheduleContext,
    delay_ms: i64,
    message: []const u8,
) !u32 {
    const store = ai_loop_store.active() orelse return error.NoScheduler;
    const info = try store.registerContinuation(
        delay_ms,
        message,
        .{ .session_id = schedule.session_id, .model = schedule.model, .title = schedule.title },
        app_io.milliTimestamp(),
    );
    return info.id;
}

fn toolContextFromRequest(request: *ChatRequest) ai_chat_types.ToolContext {
    var settings = ai_chat.currentAgentSettings();
    settings.dynamic_tools = request.dynamic_tools;
    settings.dynamic_binary_tools = request.dynamic_binary_tools;
    settings.mcp_tools = request.mcp_tools;
    settings.disabled_first_party_tools = request.disabled_first_party_tools;
    // Per-conversation override beats the global default.
    if (request.session.workingDirOverride()) |override| settings.working_dir = override;
    return .{
        .allocator = request.allocator,
        .ctx = request.session,
        .tool_host = request.tool_host,
        .tool_snapshot = request.tool_snapshot,
        .settings = settings,
        .agent_instance_id = request.agent_instance_id,
        .copilot = request.copilot,
        .reply_context = request.reply_context,
        .schedule_context = if (request.schedule_session_id.len > 0) .{
            .session_id = request.schedule_session_id,
            .model = request.model,
            .title = request.schedule_title,
        } else null,
        .schedule_continuation = toolScheduleContinuation,
        .write_context_surface_id = request.write_context_surface_id,
        .write_context_surface_id_len = request.write_context_surface_id_len,
        .secret_filter = &request.session.secret_filter,
        .software = &request.session.software,
        .approve = toolApprove,
        .cancelled = toolCancelled,
        .note = toolNote,
        .progress = toolProgress,
        .ask = toolAsk,
    };
}

/// Every tool result reaches the model and the transcript through here, so a
/// secret `password_input` typed earlier in the conversation is masked even if
/// a later command echoes it.
pub fn executeToolCall(request: *ChatRequest, call: ToolCall) ![]u8 {
    const result = try executeToolCallUnmasked(request, call);
    return request.session.secret_filter.redactOwned(request.allocator, result);
}

fn executeToolCallUnmasked(request: *ChatRequest, call: ToolCall) ![]u8 {
    if (first_party_tools.isKnown(call.name) and first_party_tools.isDisabledName(request.disabled_first_party_tools, call.name)) {
        return request.allocator.print("Tool is disabled: {s}", .{call.name});
    }
    if (std.mem.eql(u8, call.name, "subagent")) return subagentToolCall(request, call);
    if (std.mem.eql(u8, call.name, "webread") and first_party_tools.isDisabledName(request.disabled_first_party_tools, "subagent"))
        return request.allocator.dupe(u8, "Webread analysis requires the disabled subagent tool. No source was fetched.");
    var tool_ctx = toolContextFromRequest(request);
    var arena_state = std.heap.ArenaAllocator.init(request.allocator);
    defer arena_state.deinit();
    if (tool_ctx.settings.install_check) tool_ctx.created_envs = try install_guard.createdEnvironments(arena_state.allocator(), request.transcript);
    const result = try agent_tools.executeToolCall(&tool_ctx, call);
    // Write-context state may have changed inside the tool (e.g. terminal_select).
    request.write_context_surface_id = tool_ctx.write_context_surface_id;
    request.write_context_surface_id_len = tool_ctx.write_context_surface_id_len;
    // tool_snapshot may have been updated (e.g. tab_new, tab_close, ssh_profile_connect).
    request.tool_snapshot = tool_ctx.tool_snapshot;
    if (tool_ctx.webread_document) {
        var reader = WebReader{ .parent = request };
        return analyzeWebRead(request, call, result, &reader);
    }
    return result;
}

// ---------------------------------------------------------------------------
// Tests for request JSON serialization (moved out of the session owner).
// ---------------------------------------------------------------------------

test "ai chat network failure result includes endpoint and underlying error" {
    const allocator = std.testing.allocator;
    var result = try networkFailureResult(allocator, "https://api.example.test/v1/responses", error.UnknownHostName);
    defer result.deinit(allocator);
    try std.testing.expectEqualStrings(
        "HTTP request failed before response: UnknownHostName (https://api.example.test/v1/responses)",
        result.content,
    );
}

test "one-shot request protocol uses normalized session protocol" {
    const allocator = std.testing.allocator;
    const profile = OneShotProfile{
        .base_url = "https://api.anthropic.com",
        .api_key = "",
        .model = "claude-sonnet",
        .protocol = .chat_completions,
        .thinking_enabled = false,
        .reasoning_effort = "",
        .max_tokens = 8192,
    };
    const session = try Session.initWithVision(
        allocator,
        "One shot",
        profile.base_url,
        profile.api_key,
        profile.model,
        profile.protocol.name(),
        "",
        "disabled",
        profile.reasoning_effort,
        "false",
        "false",
        ai_chat.DEFAULT_VISION,
    );
    defer session.deinit();

    try std.testing.expectEqual(ApiProtocol.anthropic, oneShotRequestProtocol(session));
}

test "ai chat request json includes deepseek thinking mode" {
    const allocator = std.testing.allocator;
    var messages = [_]RequestMessage{.{
        .role = .user,
        .content = @constCast("Hello"),
    }};
    const request = ChatRequest{
        .allocator = allocator,
        .session = undefined,
        .base_url = @constCast("https://api.deepseek.com"),
        .api_key = @constCast("key"),
        .model = @constCast(ai_chat.DEFAULT_MODEL),
        .system_prompt = @constCast(ai_chat.DEFAULT_SYSTEM_PROMPT),
        .messages = messages[0..],
        .thinking_enabled = true,
        .reasoning_effort = @constCast("high"),
        .stream = false,
        .agent_enabled = false,
        .tool_host = null,
        .tool_snapshot = null,
        .started_ms = 0,
    };
    const json = try buildRequestJson(allocator, &request);
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"thinking\":{\"type\":\"enabled\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"reasoning_effort\":\"high\"") != null);
}

test "ai chat agent request json includes tool schemas" {
    const allocator = std.testing.allocator;
    var messages = [_]RequestMessage{.{
        .role = .user,
        .content = @constCast("List terminals"),
    }};
    const request = ChatRequest{
        .allocator = allocator,
        .session = undefined,
        .base_url = @constCast("https://api.deepseek.com"),
        .api_key = @constCast("key"),
        .model = @constCast(ai_chat.DEFAULT_MODEL),
        .system_prompt = @constCast(ai_chat.DEFAULT_SYSTEM_PROMPT),
        .messages = messages[0..],
        .thinking_enabled = true,
        .reasoning_effort = @constCast("high"),
        .stream = false,
        .agent_enabled = true,
        .tool_host = null,
        .tool_snapshot = null,
        .started_ms = 0,
    };
    const json = try buildRequestJson(allocator, &request);
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"tools\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"tool_choice\":\"auto\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"terminal_list\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"terminal_context\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"terminal_select\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"ssh_session_exec\"") != null);
    if (@import("../../platform/pty_command.zig").wslSessionToolsEnabled()) {
        try std.testing.expect(std.mem.indexOf(u8, json, "\"wsl_session_exec\"") != null);
    } else {
        try std.testing.expect(std.mem.indexOf(u8, json, "\"wsl_session_exec\"") == null);
    }
    try std.testing.expect(std.mem.indexOf(u8, json, "\"terminal_repl_exec\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"ssh_profile_save\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"proxy_jump\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"ssh_profile_connect\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"tab_new\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, @import("../../platform/pty_command.zig").tabNewToolPropertiesJson()) != null);
    try std.testing.expect(std.mem.indexOf(u8, json, @import("../../platform/pty_command.zig").tabKindUsage()) != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"tab_close\"") != null);
}

test "ai chat responses request json uses input and response tool schemas" {
    const allocator = std.testing.allocator;
    var calls = [_]ToolCall{.{
        .id = @constCast("call_1"),
        .name = @constCast("terminal_list"),
        .arguments = @constCast("{}"),
    }};
    var messages = [_]RequestMessage{
        .{
            .role = .user,
            .content = @constCast("List terminals"),
        },
        .{
            .role = .assistant,
            .content = @constCast(""),
            .tool_calls = calls[0..],
        },
        .{
            .role = .tool,
            .content = @constCast("surface=1"),
            .tool_call_id = @constCast("call_1"),
        },
    };
    const request = ChatRequest{
        .allocator = allocator,
        .session = undefined,
        .base_url = @constCast("https://api.openai.com/v1"),
        .api_key = @constCast("key"),
        .model = @constCast("gpt-5"),
        .protocol = .responses,
        .system_prompt = @constCast("system"),
        .messages = messages[0..],
        .thinking_enabled = true,
        .reasoning_effort = @constCast("high"),
        .stream = false,
        .agent_enabled = true,
        .tool_host = null,
        .tool_snapshot = null,
        .started_ms = 0,
    };
    const json = try buildRequestJsonForMessages(allocator, &request, messages[0..], true);
    defer allocator.free(json);

    try std.testing.expect(std.mem.indexOf(u8, json, "\"instructions\":\"system\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"input\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"messages\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"type\":\"function\",\"name\":\"terminal_list\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"type\":\"function\",\"name\":\"terminal_context\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"type\":\"function_call\",\"call_id\":\"call_1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"type\":\"function_call_output\",\"call_id\":\"call_1\",\"output\":\"surface=1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"reasoning\":{\"effort\":\"high\"}") != null);
}

test "ai chat request json replays assistant reasoning content" {
    const allocator = std.testing.allocator;
    var messages = [_]RequestMessage{.{
        .role = .assistant,
        .content = @constCast("I will inspect the system."),
        .reasoning = @constCast("Need system info before answering."),
    }};
    const request = ChatRequest{
        .allocator = allocator,
        .session = undefined,
        .base_url = @constCast("https://api.deepseek.com"),
        .api_key = @constCast("key"),
        .model = @constCast(ai_chat.DEFAULT_MODEL),
        .system_prompt = @constCast(ai_chat.DEFAULT_SYSTEM_PROMPT),
        .messages = messages[0..],
        .thinking_enabled = true,
        .reasoning_effort = @constCast("high"),
        .stream = false,
        .agent_enabled = true,
        .tool_host = null,
        .tool_snapshot = null,
        .started_ms = 0,
    };
    const json = try buildRequestJson(allocator, &request);
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"reasoning_content\":\"Need system info before answering.\"") != null);
}

test "ai chat request json adds thinking fallback for assistant tool calls without reasoning" {
    const allocator = std.testing.allocator;
    var calls = [_]ToolCall{.{
        .id = @constCast("call-1"),
        .name = @constCast("skill_info"),
        .arguments = @constCast("{}"),
    }};
    var messages = [_]RequestMessage{.{
        .role = .assistant,
        .content = @constCast(""),
        .tool_calls = calls[0..],
    }};
    const request = ChatRequest{
        .allocator = allocator,
        .session = undefined,
        .base_url = @constCast("https://api.deepseek.com"),
        .api_key = @constCast("key"),
        .model = @constCast(ai_chat.DEFAULT_MODEL),
        .system_prompt = @constCast(ai_chat.DEFAULT_SYSTEM_PROMPT),
        .messages = messages[0..],
        .thinking_enabled = true,
        .reasoning_effort = @constCast("high"),
        .stream = false,
        .agent_enabled = true,
        .tool_host = null,
        .tool_snapshot = null,
        .started_ms = 0,
    };

    const json = try buildRequestJson(allocator, &request);
    defer allocator.free(json);

    try std.testing.expect(std.mem.indexOf(u8, json, "\"reasoning_content\":\"Tool call is required before answering.\"") != null);
}

test "ai chat request json replaces invalid utf8 bytes" {
    const allocator = std.testing.allocator;
    const bad = [_]u8{ 'o', 'k', ' ', 0xff, ' ', 0xc3 };
    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);

    try ai_chat_protocol.appendJsonString(allocator, &out, bad[0..]);
    try std.testing.expectEqualStrings("\"ok \\ufffd \\ufffd\"", out.items);
}

test "ai chat streaming request asks provider to include usage" {
    const allocator = std.testing.allocator;
    var content = [_]u8{ 'h', 'i' };
    var model = [_]u8{ 'd', 'e', 'e', 'p', 's', 'e', 'e', 'k', '-', 'v', '4', '-', 'p', 'r', 'o' };
    var reasoning = [_]u8{ 'h', 'i', 'g', 'h' };
    var msg = [_]RequestMessage{.{ .role = .user, .content = content[0..] }};
    var request = ChatRequest{
        .allocator = allocator,
        .session = undefined,
        .base_url = &.{},
        .api_key = &.{},
        .model = model[0..],
        .system_prompt = &.{},
        .messages = msg[0..],
        .stream = true,
        .agent_enabled = false,
        .tool_host = null,
        .tool_snapshot = null,
        .thinking_enabled = true,
        .reasoning_effort = reasoning[0..],
        .started_ms = 0,
    };
    const body = try buildRequestJsonForMessages(allocator, &request, msg[0..], false);
    defer allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"stream_options\":{\"include_usage\":true}") != null);
}

// --- Subagent loop tests -----------------------------------------------------

const SubagentStubModel = struct {
    step: usize = 0,
    saw_base_url: [128]u8 = undefined,
    saw_base_url_len: usize = 0,
    saw_toolset: ai_chat_protocol.Toolset = .full,
    saw_memory_enabled: bool = true,
    saw_subagent_prompt: bool = false,

    fn call(ctx: ?*anyopaque, request: *const ChatRequest, messages: []const RequestMessage) anyerror!ApiResult {
        _ = messages;
        const self: *SubagentStubModel = @ptrCast(@alignCast(ctx.?));
        const a = request.allocator;
        const n = @min(request.base_url.len, self.saw_base_url.len);
        @memcpy(self.saw_base_url[0..n], request.base_url[0..n]);
        self.saw_base_url_len = n;
        self.saw_toolset = request.toolset;
        self.saw_memory_enabled = request.memory_enabled;
        self.saw_subagent_prompt = std.mem.eql(u8, request.system_prompt, @import("../../platform/agent_prompt.zig").subagentSystemPrompt);
        defer self.step += 1;
        if (self.step == 0) {
            const calls = try a.alloc(ToolCall, 1);
            calls[0] = .{
                .id = try a.dupe(u8, "c1"),
                .name = try a.dupe(u8, "write_file"),
                .arguments = try a.dupe(u8, "{}"),
            };
            return .{
                .content = try a.dupe(u8, ""),
                .tool_calls = calls,
                .usage = .{ .prompt_tokens = 8, .completion_tokens = 2, .total_tokens = 10 },
            };
        }
        return .{
            .content = try a.dupe(u8, "FINAL REPORT"),
            .usage = .{ .prompt_tokens = 4, .completion_tokens = 1, .total_tokens = 5 },
        };
    }
};

fn testSessionAndRequest(a: std.mem.Allocator) !struct { session: *Session, request: *ChatRequest } {
    const session = try Session.init(a, "test", "https://api.example", "key", "model", "prompt", "enabled", "medium", "false", "true");
    errdefer session.deinit();
    const request = try a.create(ChatRequest);
    request.* = .{
        .allocator = a,
        .session = session,
        .base_url = try a.dupe(u8, "https://api.example"),
        .api_key = try a.dupe(u8, "key"),
        .model = try a.dupe(u8, "model"),
        .system_prompt = try a.dupe(u8, "prompt"),
        .messages = &.{},
        .thinking_enabled = false,
        .reasoning_effort = try a.dupe(u8, "medium"),
        .stream = false,
        .agent_enabled = true,
        .tool_host = null,
        .tool_snapshot = null,
        .started_ms = 0,
    };
    return .{ .session = session, .request = request };
}

test "webread uses isolated subagent credentials, masked focus and source, and no tools" {
    const Stub = struct {
        fail: bool = false,
        fn call(ctx: ?*anyopaque, req: *const ChatRequest, messages: []const RequestMessage) !ApiResult {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            try std.testing.expectEqualStrings("reader-model", req.model);
            try std.testing.expect(!req.agent_enabled and !req.memory_enabled and !req.stream);
            try std.testing.expectEqual(@as(usize, 0), req.messages.len);
            try std.testing.expectEqual(@as(usize, 1), messages.len);
            const json = try buildRequestJsonForMessages(req.allocator, req, messages, req.agent_enabled);
            defer req.allocator.free(json);
            try std.testing.expect(std.mem.indexOf(u8, json, "\"tools\"") == null);
            try std.testing.expect(std.mem.indexOf(u8, json, "Focus: evidence") != null);
            try std.testing.expect(std.mem.indexOf(u8, json, "raw passage") != null);
            try std.testing.expect(std.mem.indexOf(u8, json, "test-password") == null);
            return .{
                .content = try req.allocator.dupe(u8, if (self.fail) "raw passage echoed in error" else "key findings"),
                .api_error = self.fail,
                .usage = .{ .total_tokens = 75 },
            };
        }
    };
    const a = std.testing.allocator;
    const env = try testSessionAndRequest(a);
    defer env.session.deinit();
    defer env.request.deinit();
    env.request.subagent_profile = .{
        .base_url = try a.dupe(u8, "https://override.example"),
        .api_key = try a.dupe(u8, "ok"),
        .model = try a.dupe(u8, "reader-model"),
        .protocol = .chat_completions,
        .thinking_enabled = false,
        .reasoning_effort = try a.dupe(u8, "low"),
        .max_tokens = 1024,
    };
    env.session.secret_filter.remember("test-password");
    var stub: Stub = .{};
    var reader = WebReader{ .parent = env.request, .model = .{ .ctx = &stub, .call = Stub.call } };
    const call = ToolCall{ .id = @constCast("1"), .name = @constCast("webread"), .arguments = @constCast("{\"url\":\"https://example.org\",\"focus\":\"evidence test-password\"}") };
    const source = "Content of \"https://example.org\":\nraw passage test-password";
    const report = try analyzeWebRead(env.request, call, try a.dupe(u8, source), &reader);
    defer a.free(report);
    try std.testing.expect(std.mem.indexOf(u8, report, "key findings") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "raw passage") == null);
    try std.testing.expectEqual(@as(u64, 75), env.request.subagent_usage.total_tokens);
    stub.fail = true;
    const failed = try analyzeWebRead(env.request, call, try a.dupe(u8, source), &reader);
    defer a.free(failed);
    try std.testing.expect(std.mem.indexOf(u8, failed, "ReaderModelFailed") != null);
    try std.testing.expect(std.mem.indexOf(u8, failed, "raw passage") == null);
    env.session.stop_requested.store(true, .release);
    try std.testing.expectError(error.Canceled, analyzeWebRead(env.request, call, try a.dupe(u8, source), &reader));
    try std.testing.expectEqual(@as(usize, 2), reader.step);
}

test "agent retries only an explicit context error once with smaller tool output" {
    const Stub = struct {
        calls: usize = 0,
        fn call(ctx: ?*anyopaque, req: *const ChatRequest, messages: []const RequestMessage) !ApiResult {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            const limit: usize = if (self.calls <= 2) tool_replay.LIVE_RESULT_BYTES else AgentContext.reduced_budget;
            try std.testing.expectEqual(limit, messages[0].content.len);
            return .{
                .content = try req.allocator.dupe(u8, if (self.calls == 1) "rate limited" else "This model's maximum context length is 1048576 tokens."),
                .api_error = true,
            };
        }
    };
    const a = std.testing.allocator;
    const env = try testSessionAndRequest(a);
    defer env.session.deinit();
    defer env.request.deinit();
    var messages = [_]RequestMessage{.{ .role = .tool, .content = try a.alloc(u8, 2 * tool_replay.LIVE_RESULT_BYTES) }};
    defer a.free(messages[0].content);
    @memset(messages[0].content, 'x');
    var stub: Stub = .{};
    const model = SubagentModel{ .ctx = &stub, .call = Stub.call };
    var context: AgentContext = .{};
    const limited = try context.call(model, env.request, &messages);
    defer limited.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), stub.calls);
    const rejected = try context.call(model, env.request, &messages);
    defer rejected.deinit(a);
    try std.testing.expect(rejected.api_error);
    try std.testing.expectEqual(@as(usize, 3), stub.calls);
}

test "toolContextFromRequest exposes scheduling identity" {
    const a = std.testing.allocator;
    const env = try testSessionAndRequest(a);
    defer env.session.deinit();
    defer env.request.deinit();

    env.request.schedule_session_id = try a.dupe(u8, "session-abc");
    env.request.schedule_title = try a.dupe(u8, "Long Build");

    const ctx = toolContextFromRequest(env.request);
    const schedule = ctx.schedule_context orelse return error.MissingScheduleContext;
    try std.testing.expectEqualStrings("session-abc", schedule.session_id);
    try std.testing.expectEqualStrings("model", schedule.model);
    try std.testing.expectEqualStrings("Long Build", schedule.title);
}

test "subagent loop rejects disallowed tools, returns the final report, accumulates usage" {
    const a = std.testing.allocator;
    const env = try testSessionAndRequest(a);
    defer env.session.deinit();
    defer env.request.deinit();

    var stub = SubagentStubModel{};
    const report = try runSubagentTaskWithModel(env.request, "find the answer", .{ .ctx = &stub, .call = SubagentStubModel.call });
    defer a.free(report);

    try std.testing.expectEqualStrings("FINAL REPORT", report);
    try std.testing.expect(env.request.subagent_usage_present);
    try std.testing.expectEqual(@as(u64, 15), env.request.subagent_usage.total_tokens);
    try std.testing.expectEqual(ai_chat_protocol.Toolset.subagent, stub.saw_toolset);
    try std.testing.expect(!stub.saw_memory_enabled);
    try std.testing.expect(stub.saw_subagent_prompt);

    // Progress lines landed in the session as .tool messages: the rejected
    // write_file round plus the done line with rounds + tokens.
    env.session.mutex.lock();
    defer env.session.mutex.unlock();
    var saw_running = false;
    var saw_done = false;
    for (env.session.messages.items) |msg| {
        if (msg.role != .tool) continue;
        if (std.mem.indexOf(u8, msg.content, "subagent: running write_file") != null) saw_running = true;
        if (std.mem.indexOf(u8, msg.content, "subagent: done (2 rounds, 15 tokens)") != null) saw_done = true;
    }
    try std.testing.expect(saw_running);
    try std.testing.expect(saw_done);
}

test "subagent loop applies the profile override to the sub-request" {
    const a = std.testing.allocator;
    const env = try testSessionAndRequest(a);
    defer env.session.deinit();
    defer env.request.deinit();
    env.request.subagent_profile = .{
        .base_url = try a.dupe(u8, "https://override.example"),
        .api_key = try a.dupe(u8, "ok"),
        .model = try a.dupe(u8, "om"),
        .protocol = .chat_completions,
        .thinking_enabled = false,
        .reasoning_effort = try a.dupe(u8, "low"),
        .max_tokens = 2048,
    };

    var stub = SubagentStubModel{ .step = 1 }; // first call already returns the final answer
    const report = try runSubagentTaskWithModel(env.request, "task", .{ .ctx = &stub, .call = SubagentStubModel.call });
    defer a.free(report);
    try std.testing.expectEqualStrings("https://override.example", stub.saw_base_url[0..stub.saw_base_url_len]);
}

test "subagent loop honors cancellation" {
    const a = std.testing.allocator;
    const env = try testSessionAndRequest(a);
    defer env.session.deinit();
    defer env.request.deinit();
    env.session.stop_requested.store(true, .release);

    var stub = SubagentStubModel{};
    try std.testing.expectError(error.Canceled, runSubagentTaskWithModel(env.request, "task", .{ .ctx = &stub, .call = SubagentStubModel.call }));
}

test "subagent tool call requires a task argument" {
    const a = std.testing.allocator;
    const env = try testSessionAndRequest(a);
    defer env.session.deinit();
    defer env.request.deinit();

    var call = ToolCall{
        .id = try a.dupe(u8, "c1"),
        .name = try a.dupe(u8, "subagent"),
        .arguments = try a.dupe(u8, "{}"),
    };
    defer call.deinit(a);
    const out = try executeToolCall(env.request, call);
    defer a.free(out);
    try std.testing.expectEqualStrings("Missing task", out);
}

test "executeToolCall masks a secret typed earlier in the conversation" {
    const a = std.testing.allocator;
    const env = try testSessionAndRequest(a);
    defer env.session.deinit();
    defer env.request.deinit();
    // Stand-in for a password_input secret that a later tool output echoes.
    env.session.secret_filter.remember("Missing task");

    var call = ToolCall{
        .id = try a.dupe(u8, "c1"),
        .name = try a.dupe(u8, "subagent"),
        .arguments = try a.dupe(u8, "{}"),
    };
    defer call.deinit(a);
    const out = try executeToolCall(env.request, call);
    defer a.free(out);
    try std.testing.expectEqualStrings(secret_redact.MASK, out);
}

test "executeToolCall rejects disabled subagent before the wrapper special case" {
    const a = std.testing.allocator;
    const env = try testSessionAndRequest(a);
    defer env.session.deinit();
    defer env.request.deinit();

    const disabled = try a.alloc([]u8, 1);
    disabled[0] = try a.dupe(u8, "subagent");
    env.request.disabled_first_party_tools = disabled;

    var call = ToolCall{
        .id = try a.dupe(u8, "c1"),
        .name = try a.dupe(u8, "subagent"),
        .arguments = try a.dupe(u8, "{}"),
    };
    defer call.deinit(a);

    const out = try executeToolCall(env.request, call);
    defer a.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "Tool is disabled: subagent") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Missing task") == null);
    var webread = call;
    webread.name = @constCast("webread");
    const denied = try executeToolCall(env.request, webread);
    defer a.free(denied);
    try std.testing.expect(std.mem.indexOf(u8, denied, "No source was fetched") != null);
}

test "request-owned dynamic binary tool dispatches through executeToolCall" {
    const a = std.testing.allocator;
    const saved_settings = ai_chat.currentAgentSettings();
    defer ai_chat.configureAgent(saved_settings);
    ai_chat.configureAgent(.{ .enabled = true, .permission = .full });
    const builtin = @import("builtin");
    const executable = if (builtin.os.tag == .windows) "cmd.exe" else "/bin/echo";
    const arguments = if (builtin.os.tag == .windows)
        "{\"args\":[\"/C\",\"echo\",\"hello\",\"runtime\"]}"
    else
        "{\"args\":[\"hello\",\"runtime\"]}";

    const env = try testSessionAndRequest(a);
    defer env.session.deinit();
    defer env.request.deinit();
    const runtime = try a.alloc(ai_chat_types.DynamicBinaryTool, 1);
    runtime[0] = .{
        .function_name = try a.dupe(u8, "fake_tool"),
        .executable_abs = try a.dupe(u8, executable),
        .description = try a.dupe(u8, "Echo test"),
    };
    env.request.dynamic_binary_tools = runtime;

    const out = try executeToolCall(env.request, .{
        .id = @constCast("1"),
        .name = @constCast("fake_tool"),
        .arguments = @constCast(arguments),
    });
    defer a.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "Unknown tool") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "runtime") != null);
}

test "applySubagentUsage merges into the loop total" {
    const a = std.testing.allocator;
    const env = try testSessionAndRequest(a);
    defer env.session.deinit();
    defer env.request.deinit();
    env.request.subagent_usage = .{ .prompt_tokens = 100, .completion_tokens = 20, .total_tokens = 120 };
    env.request.subagent_usage_present = true;

    var total: ApiUsage = .{ .total_tokens = 7 };
    var has_usage = false;
    applySubagentUsage(env.request, &total, &has_usage);
    try std.testing.expect(has_usage);
    try std.testing.expectEqual(@as(u64, 127), total.total_tokens);
}

// --- Agent loop: earlier tool calls and promised follow-ups -------------------

const AgentStep = struct { content: []const u8 = "", tool: []const u8 = "", arguments: []const u8 = "{}", api_error: bool = false };

const AgentStubModel = struct {
    steps: []const AgentStep,
    at: usize = 0,
    last_messages: usize = 0,
    last_bytes: usize = 0,
    saw_nudge: bool = false,

    fn call(ctx: ?*anyopaque, request: *const ChatRequest, messages: []const RequestMessage) anyerror!ApiResult {
        const self: *AgentStubModel = @ptrCast(@alignCast(ctx.?));
        const a = request.allocator;
        self.last_messages = messages.len;
        self.last_bytes = 0;
        for (messages) |message| self.last_bytes += message.content.len;
        const last = messages[messages.len - 1];
        if (last.role == .user and std.mem.eql(u8, last.content, followup_promise.NUDGE)) self.saw_nudge = true;
        const step = self.steps[self.at];
        self.at += 1;
        if (step.tool.len == 0) return .{ .content = try a.dupe(u8, step.content), .api_error = step.api_error };
        const calls = try a.alloc(ToolCall, 1);
        calls[0] = .{ .id = try a.dupe(u8, "c1"), .name = try a.dupe(u8, step.tool), .arguments = try a.dupe(u8, step.arguments) };
        return .{ .content = try a.dupe(u8, step.content), .tool_calls = calls };
    }
};

const AgentTestEnv = struct {
    tmp: std.testing.TmpDir,
    path: []u8,
    store: ai_loop_store.Store,
    session: *Session,
    request: *ChatRequest,
    saved_settings: ai_chat_types.AgentSettings,

    fn init(self: *AgentTestEnv, a: std.mem.Allocator) !void {
        self.saved_settings = ai_chat.currentAgentSettings();
        // Nobody is there to approve a command.
        ai_chat.configureAgent(.{ .permission = .full });
        self.tmp = std.testing.tmpDir(.{});
        const dir_path = try self.tmp.dir.realPathFileAlloc(app_io.io(), ".", a);
        defer a.free(dir_path);
        self.path = try std.fs.path.join(a, &.{ dir_path, "loop_tasks.json" });
        self.store = ai_loop_store.Store.init(a, self.path);
        ai_loop_store.setActive(&self.store);
        const env = try testSessionAndRequest(a);
        self.session = env.session;
        self.request = env.request;
        self.request.schedule_session_id = try a.dupe(u8, "session-abc");
        const messages = try a.alloc(RequestMessage, 1);
        messages[0] = try requestMessageWithClonedFields(a, .user, "install it", null, null, null, null);
        self.request.messages = messages;
    }

    fn deinit(self: *AgentTestEnv, a: std.mem.Allocator) void {
        ai_chat.configureAgent(self.saved_settings);
        self.request.deinit();
        self.session.deinit();
        ai_loop_store.clearActive();
        self.store.deinit();
        a.free(self.path);
        self.tmp.cleanup();
    }
};

const PROMISE = "`mamba` 仍在运行，已安排 5 分钟后继续检查。";

test "agent loop asks once for the missing schedule when a reply only promises a check" {
    const a = std.testing.allocator;
    var env: AgentTestEnv = undefined;
    try env.init(a);
    defer env.deinit(a);

    var stub = AgentStubModel{ .steps = &.{
        .{ .content = PROMISE },
        .{ .tool = "continue_later", .arguments = "{\"delay\":\"5m\"}" },
        .{ .content = PROMISE },
    } };
    const result = try runAgentRequestWithModel(env.request, .{ .ctx = &stub, .call = AgentStubModel.call });
    defer result.deinit(a);

    try std.testing.expect(stub.saw_nudge);
    try std.testing.expectEqual(@as(usize, 3), stub.at);
    // The schedule is real now, so the reply stands as written.
    try std.testing.expectEqualStrings(PROMISE, result.content);
    const pending = try env.store.snapshotForSession(a, "session-abc", .watch);
    defer ai_loop_store.freeSnapshot(a, pending);
    try std.testing.expectEqual(@as(usize, 1), pending.len);
}

test "agent loop tells the user when the promised check is still not scheduled" {
    const a = std.testing.allocator;
    var env: AgentTestEnv = undefined;
    try env.init(a);
    defer env.deinit(a);

    var stub = AgentStubModel{ .steps = &.{ .{ .content = PROMISE }, .{ .content = PROMISE } } };
    const result = try runAgentRequestWithModel(env.request, .{ .ctx = &stub, .call = AgentStubModel.call });
    defer result.deinit(a);

    try std.testing.expectEqual(@as(usize, 2), stub.at);
    try std.testing.expectEqualStrings(PROMISE ++ followup_promise.NOTICE, result.content);
}

test "agent loop leaves a promise alone when a follow-up is already waiting" {
    const a = std.testing.allocator;
    var env: AgentTestEnv = undefined;
    try env.init(a);
    defer env.deinit(a);
    _ = try env.store.registerContinuation(60_000, "check", .{ .session_id = "session-abc", .model = "m", .title = "t" }, 0);

    var stub = AgentStubModel{ .steps = &.{.{ .content = PROMISE }} };
    const result = try runAgentRequestWithModel(env.request, .{ .ctx = &stub, .call = AgentStubModel.call });
    defer result.deinit(a);

    try std.testing.expect(!stub.saw_nudge);
    try std.testing.expectEqualStrings(PROMISE, result.content);
}

test "agent loop asks once for an answer when the reply is empty" {
    const a = std.testing.allocator;
    var env: AgentTestEnv = undefined;
    try env.init(a);
    defer env.deinit(a);

    var stub = AgentStubModel{ .steps = &.{ .{ .content = " \n" }, .{ .content = "Installed." } } };
    const answered = try runAgentRequestWithModel(env.request, .{ .ctx = &stub, .call = AgentStubModel.call });
    defer answered.deinit(a);
    try std.testing.expectEqualStrings("Installed.", answered.content);
    // Only the question was added; an empty assistant message is refused by some APIs.
    try std.testing.expectEqual(env.request.messages.len + 1, stub.last_messages);

    stub = AgentStubModel{ .steps = &.{ .{}, .{} } };
    const silent = try runAgentRequestWithModel(env.request, .{ .ctx = &stub, .call = AgentStubModel.call });
    defer silent.deinit(a);
    try std.testing.expectStringStartsWith(silent.content, "> **WispTerm:** ");
}

test "agent loop asks again for a garbled answer after work, and marks it when that fails" {
    const a = std.testing.allocator;
    var env: AgentTestEnv = undefined;
    try env.init(a);
    defer env.deinit(a);
    const garbled = "% (01</<></></>\n\n>  /1/x</>>/w7x to / / file/tools/d to file /./xxx200x/x50 to";
    const work = AgentStep{ .tool = "no_such_tool" };

    var stub = AgentStubModel{ .steps = &.{ work, .{ .content = garbled }, .{ .content = "Installed." } } };
    const answered = try runAgentRequestWithModel(env.request, .{ .ctx = &stub, .call = AgentStubModel.call });
    defer answered.deinit(a);
    try std.testing.expectEqualStrings("Installed.", answered.content);

    stub = AgentStubModel{ .steps = &.{ work, .{ .content = garbled }, .{ .content = garbled } } };
    const marked = try runAgentRequestWithModel(env.request, .{ .ctx = &stub, .call = AgentStubModel.call });
    defer marked.deinit(a);
    try std.testing.expectStringStartsWith(marked.content, garbled ++ "\n\n> **WispTerm:** ");
}

test "agent loop shortens older tool output when the model cannot read it all" {
    const a = std.testing.allocator;
    var env: AgentTestEnv = undefined;
    try env.init(a);
    defer env.deinit(a);
    const too_long = AgentStep{ .content = "{\"error\":{\"message\":\"request (69441 tokens) exceeds the available context size (65536 tokens)\"}}", .api_error = true };
    // The unknown tool's result repeats its long name.
    const work = AgentStep{ .tool = &@as([60_000]u8, @splat('x')) };

    var stub = AgentStubModel{ .steps = &.{ work, too_long, .{ .content = "Installed." } } };
    const answered = try runAgentRequestWithModel(env.request, .{ .ctx = &stub, .call = AgentStubModel.call });
    defer answered.deinit(a);
    try std.testing.expectEqualStrings("Installed.", answered.content);
    try std.testing.expect(stub.last_bytes < 40 * 1024);

    stub = AgentStubModel{ .steps = &.{too_long} };
    const stopped = try runAgentRequestWithModel(env.request, .{ .ctx = &stub, .call = AgentStubModel.call });
    defer stopped.deinit(a);
    try std.testing.expectStringStartsWith(stopped.content, "> **WispTerm:** ");
    try std.testing.expect(std.mem.indexOf(u8, stopped.content, "69441 tokens") != null);
}

test "agent loop compares unchecked work also without a tool call, and says when it could not" {
    const a = std.testing.allocator;
    var env: AgentTestEnv = undefined;
    try env.init(a);
    defer env.deinit(a);
    ai_chat.configureAgent(.{ .permission = .full, .install_check = true });
    const software = &env.session.software;
    try software.note(a, .{ .kind = .ssh, .surface_id = "gone" });
    // Counts how often the terminals are looked up, which every comparison does.
    const Looks = struct {
        count: usize = 0,
        fn collect(ctx: *anyopaque, _: std.mem.Allocator) anyerror!ai_chat_types.ToolSnapshot {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
            return error.NoTerminals;
        }
    };
    var looks = Looks{};
    var host: ai_chat_types.ToolHost = undefined;
    host.ctx = &looks;
    host.collectSnapshot = Looks.collect;
    env.request.tool_host = host;

    // Nothing that could change software ran: nothing to say.
    var stub = AgentStubModel{ .steps = &.{.{ .content = "Hello." }} };
    const plain = try runAgentRequestWithModel(env.request, .{ .ctx = &stub, .call = AgentStubModel.call });
    defer plain.deinit(a);
    try std.testing.expectEqualStrings("Hello.", plain.content);
    // Neither after a tool call: ordinary work is not compared, so the closed
    // terminal does not matter.
    stub = AgentStubModel{ .steps = &.{ .{ .tool = "no_such_tool" }, .{ .content = "Done." } } };
    const worked = try runAgentRequestWithModel(env.request, .{ .ctx = &stub, .call = AgentStubModel.call });
    defer worked.deinit(a);
    try std.testing.expectEqualStrings("Done.", worked.content);
    try std.testing.expectEqual(@as(usize, 0), looks.count);

    // The terminal cannot be compared; the user reads that once.
    software.expectChange();
    stub = AgentStubModel{ .steps = &.{.{ .content = "Installed." }} };
    const marked = try runAgentRequestWithModel(env.request, .{ .ctx = &stub, .call = AgentStubModel.call });
    defer marked.deinit(a);
    try std.testing.expectStringStartsWith(marked.content, "Installed.\n\n> **WispTerm:** ");
    try std.testing.expect(looks.count > 0);
    stub = AgentStubModel{ .steps = &.{.{ .content = "Anything else?" }} };
    const again = try runAgentRequestWithModel(env.request, .{ .ctx = &stub, .call = AgentStubModel.call });
    defer again.deinit(a);
    try std.testing.expectEqualStrings("Anything else?", again.content);
    try std.testing.expect(software.unchecked);

    // Switched off, nothing is looked for.
    software.expectChange();
    ai_chat.configureAgent(.{ .permission = .full });
    stub = AgentStubModel{ .steps = &.{.{ .content = "Installed." }} };
    const off = try runAgentRequestWithModel(env.request, .{ .ctx = &stub, .call = AgentStubModel.call });
    defer off.deinit(a);
    try std.testing.expectEqualStrings("Installed.", off.content);
    ai_chat.configureAgent(.{ .permission = .full, .install_check = true });

    // A follow-up will look again, so a reply before it needs no note.
    software.expectChange();
    _ = try env.store.registerContinuation(60_000, "check", .{ .session_id = "session-abc", .model = "m", .title = "t" }, 0);
    stub = AgentStubModel{ .steps = &.{.{ .content = "Still downloading." }} };
    const waiting = try runAgentRequestWithModel(env.request, .{ .ctx = &stub, .call = AgentStubModel.call });
    defer waiting.deinit(a);
    try std.testing.expectEqualStrings("Still downloading.", waiting.content);
}

test "a new default is asked about once, and the answer decides" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Asked = struct {
        answer: ai_chat_types.AskResult,
        count: usize = 0,
        fn ask(ctx: *anyopaque, question: []const u8, _: []const ai_chat_types.QuestionOption) ai_chat_types.AskResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
            std.debug.assert(std.mem.indexOf(u8, question, "/new/flow") != null);
            return self.answer;
        }
        fn approve(_: *anyopaque, _: []const u8, _: []const u8, _: []const u8) bool {
            return true;
        }
        fn cancelled(_: *anyopaque) bool {
            return false;
        }
    };
    const sweep = existing_copies.Sweep{ .finished = true, .new_programs = 1, .harms = &.{.{ .kind = .default, .what = "flow", .now = "/new/flow", .before = "/old/flow" }} };
    for ([_]struct { answer: ai_chat_types.AskResult, left: usize, said: []const u8 }{
        .{ .answer = .{ .option_index = 1 }, .left = 0, .said = "" },
        .{ .answer = .{ .option_index = 0 }, .left = 1, .said = "Start what I had before." },
        .{ .answer = .{ .custom = "别动我原来的环境" }, .left = 1, .said = "别动我原来的环境" },
    }) |case| {
        var asked = Asked{ .answer = case.answer };
        const ctx = ai_chat_types.ToolContext{ .allocator = a, .ctx = &asked, .tool_host = null, .tool_snapshot = null, .settings = .{}, .approve = Asked.approve, .cancelled = Asked.cancelled, .ask = Asked.ask };
        var software = software_state.State{};
        defer software.deinit(a);
        const first = try decideChanges(&ctx, arena, a, &software, sweep);
        try std.testing.expectEqual(case.left, first.harms.len);
        try std.testing.expectEqualStrings(case.said, first.answer);
        const second = try decideChanges(&ctx, arena, a, &software, sweep);
        try std.testing.expectEqual(case.left, second.harms.len);
        try std.testing.expectEqual(@as(usize, 1), asked.count);
        // Undone: nothing is left to say.
        const undone = try decideChanges(&ctx, arena, a, &software, .{ .finished = true, .new_programs = 1 });
        try std.testing.expectEqual(@as(usize, 0), undone.harms.len + undone.answer.len);
    }
}

const USAGE_REPLY = "Done.\n```bash\nconda activate st13\nsamtools --version\n```";
/// An install that the stub agent "runs"; the tool itself fails without a host.
const USAGE_INSTALL = AgentStep{ .tool = "ssh_session_exec", .arguments = "{\"surface_id\":\"s\",\"command\":\"conda create -y -n st13 samtools=1.3\"}" };

test "agent loop sends a reply with untested usage back twice, then marks it" {
    const a = std.testing.allocator;
    var env: AgentTestEnv = undefined;
    try env.init(a);
    defer env.deinit(a);
    env.request.usage_check = true;

    var stub = AgentStubModel{ .steps = &.{ USAGE_INSTALL, .{ .content = USAGE_REPLY }, .{ .content = USAGE_REPLY }, .{ .content = USAGE_REPLY } } };
    const result = try runAgentRequestWithModel(env.request, .{ .ctx = &stub, .call = AgentStubModel.call });
    defer result.deinit(a);

    try std.testing.expectEqual(@as(usize, 4), stub.at);
    try std.testing.expectStringStartsWith(result.content, USAGE_REPLY ++ "\n\n> **WispTerm:**");
    try std.testing.expect(std.mem.endsWith(u8, result.content, "\n> - `samtools --version`"));
}

test "agent loop accepts a corrected reply, and leaves replies alone when it is off" {
    const a = std.testing.allocator;
    var env: AgentTestEnv = undefined;
    try env.init(a);
    defer env.deinit(a);

    env.request.usage_check = true;
    var stub = AgentStubModel{ .steps = &.{ USAGE_INSTALL, .{ .content = USAGE_REPLY }, .{ .content = "Installed, but I could not make it usable." } } };
    const corrected = try runAgentRequestWithModel(env.request, .{ .ctx = &stub, .call = AgentStubModel.call });
    defer corrected.deinit(a);
    try std.testing.expectEqualStrings("Installed, but I could not make it usable.", corrected.content);

    env.request.usage_check = false;
    stub = AgentStubModel{ .steps = &.{ USAGE_INSTALL, .{ .content = USAGE_REPLY } } };
    const untouched = try runAgentRequestWithModel(env.request, .{ .ctx = &stub, .call = AgentStubModel.call });
    defer untouched.deinit(a);
    try std.testing.expectEqualStrings(USAGE_REPLY, untouched.content);
}

test "usage_check is offered only when it is on" {
    const a = std.testing.allocator;
    var env: AgentTestEnv = undefined;
    try env.init(a);
    defer env.deinit(a);
    for ([_]bool{ false, true }) |on| {
        env.request.usage_check = on;
        const json = try buildRequestJsonForMessages(a, env.request, env.request.messages, true);
        defer a.free(json);
        try std.testing.expectEqual(on, std.mem.indexOf(u8, json, "\"name\":\"usage_check\"") != null);
    }
}

test "tool calls of a finished turn are sent with the next request but not persisted" {
    const a = std.testing.allocator;
    var env: AgentTestEnv = undefined;
    try env.init(a);
    defer env.deinit(a);
    const session = env.session;
    try session.messages.append(a, .{ .role = .user, .content = try a.dupe(u8, "install it") });

    var stub = AgentStubModel{ .steps = &.{
        .{ .tool = "continue_later", .arguments = "{\"delay\":\"5m\"}" },
        .{ .content = PROMISE },
    } };
    const result = try runAgentRequestWithModel(env.request, .{ .ctx = &stub, .call = AgentStubModel.call });
    defer result.deinit(a);
    session_results.appendAssistantResult(session, result, 0);

    session.mutex.lock();
    defer session.mutex.unlock();
    const with_tools = try session.buildRequestMessagesLocked(null, null, true);
    defer {
        for (with_tools) |m| m.deinit(a);
        a.free(with_tools);
    }
    try std.testing.expectEqual(@as(usize, 4), with_tools.len);
    const sent = with_tools[1].tool_calls.?[0];
    try std.testing.expectEqualStrings("continue_later", sent.name);
    try std.testing.expectEqualStrings("{\"delay\":\"5m\"}", sent.arguments);
    try std.testing.expectEqualStrings(sent.id, with_tools[2].tool_call_id.?);
    try std.testing.expect(std.mem.startsWith(u8, with_tools[2].content, "Scheduled continuation #"));
    try std.testing.expectEqualStrings(PROMISE, with_tools[3].content);

    // A request without tools must not carry tool calls: some providers reject it.
    const without = try session.buildRequestMessagesLocked(null, null, false);
    defer {
        for (without) |m| m.deinit(a);
        a.free(without);
    }
    try std.testing.expectEqual(@as(usize, 2), without.len);
}
