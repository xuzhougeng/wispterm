//! Native renderer for assistant conversation sessions.

const app_io = @import("../../runtime.zig");
const std = @import("std");
const AppWindow = @import("../../AppWindow.zig");
const ai_chat = @import("../../assistant/conversation/session.zig");
const ai_model_switch = @import("../../assistant/conversation/model_switch.zig");
const i18n = @import("../../i18n.zig");
const composer_layout = @import("../../assistant/conversation/composer_layout.zig");
const scrollbar_model = @import("../../assistant/conversation/scrollbar_model.zig");
const md = @import("../../markdown_text.zig");
const table_hscroll = @import("../../assistant/conversation/table_hscroll.zig");
const question_hscroll = @import("../../assistant/conversation/question_hscroll.zig");
const question_select = @import("../../assistant/conversation/question_select.zig");
const question_answer = @import("../../assistant/conversation/question_answer.zig");
const detail_wrap = @import("../../composer_detail_wrap.zig");

// Transcript scrollbar interaction state (one mouse). Set by input.zig,
// read by the fade computation in renderTranscriptScrollbar.
pub threadlocal var g_transcript_scrollbar_hover: bool = false;
pub threadlocal var g_transcript_scrollbar_dragging: bool = false;

/// Vertical layout of one message within a transcript pass.
const BlockMetrics = struct {
    block_h: f32,
    reasoning_h: f32,
    footer_h: f32,
    gap: f32,
};

/// Transcript measurements that outlive a frame (see transcript_wrap.zig),
/// plus the current paint pass's per-message metrics so `render` measures each
/// message once. Per render thread, like the titlebar glyph cache whose
/// advances it is keyed on; freed by `deinitMeasureCache` at window teardown.
const MeasureState = struct {
    cache: transcript_wrap.Cache = .{},
    blocks: std.ArrayListUnmanaged(BlockMetrics) = .empty,
    /// Body hashes computed in the current paint pass, by slice address.
    /// `render` holds the session mutex for the whole pass, so a body cannot
    /// change between its layout lookup and its paint lookup; the second one
    /// reuses the hash instead of re-reading the whole body.
    pass_hashes: [64]PassHash = @splat(.{}),
    in_pass: bool = false,
};
const PassHash = struct { ptr: usize = 0, len: usize = 0, hash: u64 = 0, pass: u64 = 0 };
threadlocal var g_measure: MeasureState = .{};

/// Paint passes between cache sweeps, and how many passes an entry may go
/// untouched (e.g. a background tab's transcript) before it is dropped.
const MEASURE_SWEEP_INTERVAL: u64 = 8;
const MEASURE_MAX_AGE: u64 = 32;

pub fn deinitMeasureCache(allocator: std.mem.Allocator) void {
    g_measure.cache.deinit(allocator);
    g_measure.blocks.deinit(allocator);
    g_measure = .{};
}

const TABLE_MAX_COLS = md.TABLE_MAX_COLS;
const nextSourceLine = md.nextSourceLine;
const cleanInline = md.cleanInline;
const isTableSeparatorLine = md.isTableSeparatorLine;
const parseTableRowCells = md.parseTableRowCells;
const isMarkdownTableStart = md.isMarkdownTableStart;
const tableBlockEnd = md.tableBlockEnd;

const font = AppWindow.font;
const titlebar = AppWindow.titlebar;
const ui_pipeline = @import("../ui_pipeline.zig");
const ai_chat_layout = @import("../../assistant/conversation/layout.zig");
const transcript_wrap = @import("transcript_wrap.zig");

pub const LINE_PAD_X: f32 = 18;
pub const HEADER_H: f32 = 54;
pub const INPUT_H: f32 = composer_layout.input_min_h;
pub const INPUT_MAX_H: f32 = composer_layout.input_max_h;
pub const INPUT_FIELD_PAD_TOP: f32 = composer_layout.Field.pad_top;
const PERMISSION_CHIP_W: f32 = 104;
const PERMISSION_CHIP_H: f32 = 24;
const PERMISSION_CHIP_GAP: f32 = 12;
const STATUS_SLOT_W: f32 = 280;
// Wide panels (a full AI-chat tab) show the status as text plus an "Esc Stop"
// button while a request runs.
const STOP_BUTTON_W: f32 = 104;
const STOP_BUTTON_H: f32 = 28;
// The narrow copilot sidebar (compact mode) collapses the status into a small
// colored disc instead. STATUS_DOT_HIT is the (larger) clickable square that
// stops an in-flight request when the dot is busy/yellow.
const STATUS_DOT_D: f32 = 9;
const STATUS_DOT_HIT: f32 = 28;
// Trailing room after the status dot. It used to clear a × close button drawn
// over the header's right end; the right dock's tab row now owns open/close,
// so the dot only keeps a small gap from the panel edge.
const COMPACT_STATUS_TRAILING_RESERVE: f32 = 4;
const MODE_SLOT_W: f32 = 84;
// Effort chip: gap before the mode label, and the model label width it must
// leave before it is hidden on narrow headers.
const EFFORT_CHIP_GAP: f32 = 16;
const EFFORT_CHIP_MIN_MODEL_W: f32 = 52;
// Gap between a header label and the next control (queue count, status).
const HEADER_LABEL_GAP: f32 = 12;
// "Esc Stop" label inset inside the stop button: icon column on the left,
// padding on the right.
const STOP_LABEL_X: f32 = 28;
const STOP_LABEL_PAD_R: f32 = 6;
const INPUT_SCROLLBAR_GUTTER: f32 = 10;
const INPUT_SCROLLBAR_W: f32 = 4;
const INPUT_SCROLLBAR_PAD: f32 = 7;
const INPUT_SCROLLBAR_HIT_PAD: f32 = 5;
const BUBBLE_PAD_X: f32 = 14;
const BUBBLE_PAD_Y: f32 = 10;
const BUBBLE_GAP: f32 = 12;
const USAGE_FOOTER_PAD_TOP: f32 = 4;
const APPROVAL_GAP: f32 = 12;
const COPY_BUTTON_SIZE: f32 = 24;
const COPY_BUTTON_PAD: f32 = 8;
// Per-block (code fence / table) copy buttons hug the block's top-right corner
// tighter than the bubble button, since a fence line is shorter than the bubble
// header.
const BLOCK_COPY_BUTTON_PAD: f32 = 4;
const DETAIL_PAD_X: f32 = 14;
const DETAIL_PAD_Y: f32 = 10;
const DETAIL_ARROW_W: f32 = 12;

/// Collapse-arrow column: the wider of ">" and "v" as drawn (twice the 1x
/// width on Retina), so the arrow is never truncated to nothing.
fn detailArrowW() f32 {
    return ai_chat_layout.labelSlotWidth(DETAIL_ARROW_W, @max(titlebarTextWidth(">"), titlebarTextWidth("v")), 0);
}
const DETAIL_RULE_W: f32 = 3;
/// Gap between an expanded activity group's header row and its first card.
const GROUP_HEADER_GAP: f32 = 6;
const TABLE_CELL_PAD_X: f32 = 10;
const TABLE_MIN_COL_W: f32 = 56;
const TABLE_CELL_PAD_Y: f32 = 5;
const TABLE_TOOLBAR_H: f32 = 32;
const SUGGESTION_ROW_H: f32 = 28;
const SUGGESTION_PAD_Y: f32 = 6;
const SUGGESTION_GAP: f32 = 6;
const SUGGESTION_MAX_W: f32 = 1120;
const SUGGESTION_COMMAND_W: f32 = 420;
const SUGGESTION_PAD_X: f32 = 18;
const SUGGESTION_COLUMN_GAP: f32 = 34;
// Vertical padding around the divider that separates the suggestion list from
// the selected item's full-description detail panel.
const SUGGESTION_DETAIL_GAP: f32 = 8;
// Gap kept between the top of the suggestion popup and the chat header bar, so a
// long skill/tool list caps its row count instead of growing under the header.
const SUGGESTION_TOP_GAP: f32 = 8;
const MISSING_API_KEY_ACTION_TEXT = "Missing API key. Click to configure";

pub const HitTarget = union(enum) {
    copy_message: usize,
    /// Click on a code block / table's own copy button: copy just that block's
    /// source (a byte range of the message), not the whole message.
    copy_span: CopySpan,
    toggle_tool: usize,
    /// Click on an activity group's header row: toggle the whole run of tool
    /// cards between one summary row and individual cards.
    toggle_tool_group: usize,
    toggle_reasoning: usize,
    /// Press on the question or a visible option row of a pending ask_user
    /// card. It starts a text selection; a release without a drag on an
    /// option row chooses that option.
    question_text: QuestionTextHit,
    question_scrollbar: QuestionScrollbarHit,
};

pub const CopySpan = struct {
    message_index: usize,
    start: usize,
    end: usize,
};

/// Visible option rows in the question card before it scrolls. Beyond this, the
/// extra options are still answerable by typing the option number in the
/// composer (consistent with the WeChat digit reply).
const MAX_VISIBLE_QUESTION_OPTIONS: usize = 6;

pub const QuestionTextHit = struct {
    generation: u64,
    point: question_select.Point,
    /// Visible option under the press, chosen by a plain click.
    option: ?usize,
};

pub const TranscriptTextHit = struct {
    message_index: usize,
    byte_offset: usize,
};

pub const InputCursorRect = struct {
    x: f32,
    row: usize,
};

pub const InputLayout = struct {
    input_h: f32,
    field_x: f32,
    field_y: f32,
    field_w: f32,
    field_h: f32,
    text_x: f32,
    text_w: f32,
};

pub const InputFieldMetrics = struct {
    max_cols: usize,
    visible_rows: usize,
};

pub const InputScrollbarHit = struct {
    drag_offset_px: f32,
};

pub const InputScrollbarDrag = struct {
    row: usize,
    max_cols: usize,
    visible_rows: usize,
};

const InputScrollbarGeometry = struct {
    track_x: f32,
    track_top_px: f32,
    track_h: f32,
    thumb_top_px: f32,
    thumb_h: f32,
    max_scroll_row: usize,
};

fn titlebarTextWidth(text: []const u8) f32 {
    var total: f32 = 0;
    var view = std.unicode.Utf8View.init(text) catch return 0;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| total += titlebar.titlebarGlyphAdvance(cp);
    return total;
}

/// Draw a reference pill above the composer field for pending image attachments.
/// The label is meant to be copied mentally into the prompt, e.g.
/// "look at [Image #1]".
fn renderPendingImageBadge(session: *ai_chat.Session, layout: InputLayout, bg: [3]f32, fg: [3]f32, accent: [3]f32) void {
    var buf: [32]u8 = undefined;
    const label = composer_layout.pendingImageBadgeLabel(session.pendingImageCount(), &buf) orelse return;
    const text_w = titlebarTextWidth(label);
    const pad_x: f32 = 7;
    const badge_w = text_w + pad_x * 2;
    const badge_h = font.g_titlebar_cell_height + 6;
    const rect = composer_layout.pendingImageBadgeRect(layout.field_x, layout.field_y, layout.field_h, badge_w, badge_h);
    ui_pipeline.fillQuadAlpha(rect.x, rect.y, rect.w, rect.h, accent, 0.20);
    ui_pipeline.fillQuadAlpha(rect.x, rect.y, rect.w, 1, accent, 0.5);
    _ = titlebar.renderTextLimited(label, rect.x + pad_x, rect.y + 3, mixColor(bg, fg, 0.92), text_w + 2);
}

pub fn render(
    session: *ai_chat.Session,
    window_width: f32,
    window_height: f32,
    titlebar_offset: f32,
    chat_x: f32,
    chat_w: f32,
    compact: bool,
) void {
    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const panel = mixColor(bg, fg, 0.045);
    const line = mixColor(bg, fg, 0.18);

    const frame = ai_chat_layout.panelFrame(window_height, titlebar_offset, chat_x, chat_w, HEADER_H) orelse return;
    const x = frame.x;
    const w = frame.w;
    const top = frame.top_px;

    ui_pipeline.fillQuad(frame.panel.x, frame.panel.y, frame.panel.w, frame.panel.h, bg);

    session.mutex.lock();
    defer session.mutex.unlock();

    const header_y = frame.header.y;
    ui_pipeline.fillQuadAlpha(frame.header.x, frame.header.y, frame.header.w, frame.header.h, panel, 0.95);
    ui_pipeline.fillQuadAlpha(frame.header_rule.x, frame.header_rule.y, frame.header_rule.w, frame.header_rule.h, line, 0.8);
    const permission = ai_chat.agentPermission();
    // A compact Copilot only renders a status dot, but the generic permission
    // layout used to reserve a full status-text slot here. That left barely a
    // handful of pixels for both the model and the Agent label. Anchor the
    // chip beside the dot in compact mode and give the model the reclaimed
    // header width.
    const chip_x = headerPermissionChipX(x, w, compact);
    const mode_text = headerModeText(session);
    const mode_slot_w = headerModeSlotW(mode_text);
    const header_row = headerRowLocked(session, x, w, top, compact);
    const mode_x = header_row.mode_x;

    // Model label fills the space left of the effort chip (or the mode slot);
    // it is hidden when the panel (e.g. the narrow copilot sidebar) is too
    // tight to show it without overlapping the controls.
    const model_x = x + LINE_PAD_X;
    if (header_row.model_limit > 24) {
        _ = titlebar.renderTextLimited(session.model(), model_x, header_y + 10, mixColor(fg, accent, 0.12), header_row.model_limit);
    }
    if (header_row.effort_x) |effort_x| {
        const effort_w = titlebarTextWidth(session.reasoningEffort());
        _ = titlebar.renderTextLimited(session.reasoningEffort(), effort_x, header_y + 10, mixColor(fg, accent, 0.18), effort_w + 2);
        ui_pipeline.fillQuadAlpha(effort_x, header_y + 8, effort_w, 1, accent, 0.26);
    }
    if (header_row.show_mode) {
        _ = titlebar.renderTextLimited(mode_text, mode_x, header_y + 10, mixColor(fg, accent, 0.18), mode_slot_w);
    }

    const perm_text = permissionDisplayName(permission);
    if (header_row.show_permission) {
        const perm_color = switch (permission) {
            .confirm => mixColor(bg, fg, 0.66),
            .auto => mixColor(fg, accent, 0.12),
            .full => mixColor(fg, accent, 0.25),
        };
        _ = titlebar.renderTextLimited(perm_text, chip_x, header_y + 10, perm_color, PERMISSION_CHIP_W);
        const perm_alpha: f32 = switch (permission) {
            .confirm => 0.16,
            .auto => 0.26,
            .full => 0.38,
        };
        ui_pipeline.fillQuadAlpha(chip_x, header_y + 8, PERMISSION_CHIP_W - 8, 1, accent, perm_alpha);
    }

    if (compact) {
        // Narrow copilot sidebar: collapse the status into a colored dot.
        //   green  (palette[2]) = ready / done / idle
        //   yellow (palette[3]) = in progress; the dot doubles as the click
        //                         target to stop the request (Esc also works)
        //   red    (palette[1]) = stopped / error; the dot keeps its actionable
        //                         status text alongside it (e.g. "Missing API
        //                         key"), which takes the mode/permission labels'
        //                         space while it is shown
        const status_kind = session.statusKind();
        const dot_color = switch (status_kind) {
            .ready => AppWindow.g_theme.palette[2],
            .busy => AppWindow.g_theme.palette[3],
            .stopped => AppWindow.g_theme.palette[1],
        };
        if (status_kind == .stopped) {
            _ = titlebar.renderTextLimited(headerStatusText(session), header_row.status_x, header_y + 10, dot_color, header_row.status_w);
            ui_pipeline.fillQuadAlpha(header_row.status_x, header_y + 8, header_row.status_w, 1, dot_color, 0.34);
        }
        const dot_hit = statusDotRect(x, w, top);
        fillDot(dot_hit.x + dot_hit.w / 2, header_y + HEADER_H / 2, STATUS_DOT_D, dot_color);
    } else if (session.request_inflight) {
        // Wide tab: keep the original status text / "Esc Stop" button.
        renderStopButton(stopButtonRect(x, w, top), window_height, session.request_stopping);
    } else {
        const missing_api_key = session.missingApiKey();
        const status_text = headerStatusText(session);
        const status_color = if (missing_api_key) mixColor(fg, accent, 0.22) else mixColor(bg, fg, 0.62);
        const status_rect = wideStatusRect(x, w, top, status_text);
        _ = titlebar.renderTextLimited(status_text, status_rect.x, header_y + 10, status_color, status_rect.w);
        if (missing_api_key) {
            ui_pipeline.fillQuadAlpha(status_rect.x, header_y + 8, status_rect.w, 1, accent, 0.34);
        }
    }

    // Busy 且有排队 prompt 时，在 header 状态区左侧显示队列计数；放不下时
    // 缩成 "+N"，再放不下就隐藏，绝不压到权限标签上。
    if (session.request_inflight and session.prompt_queue.len() > 0) {
        var full_buf: [24]u8 = undefined;
        var short_buf: [16]u8 = undefined;
        const full = std.mem.print(&full_buf, "Queued: {d}", .{session.prompt_queue.len()}) catch "";
        const short = std.mem.print(&short_buf, "+{d}", .{session.prompt_queue.len()}) catch "";
        const anchor_x = if (compact) statusDotRect(x, w, top).x else stopButtonRect(x, w, top).x;
        const left_bound = if (header_row.show_permission) chip_x + titlebarTextWidth(perm_text) + HEADER_LABEL_GAP else mode_x + mode_slot_w;
        const full_w = titlebarTextWidth(full);
        const short_w = titlebarTextWidth(short);
        if (ai_chat_layout.queueLabel(anchor_x, @max(left_bound, x + LINE_PAD_X), HEADER_LABEL_GAP, full_w, short_w)) |q| {
            const text = if (q.short) short else full;
            _ = titlebar.renderTextLimited(text, q.x, header_y + 10, mixColor(fg, accent, 0.18), (if (q.short) short_w else full_w) + 2);
        }
    }

    const input_text = session.input();
    const layout = inputLayout(x, w, input_text);
    const input_h = layout.input_h;
    const input_band = ai_chat_layout.inputBand(frame, input_h);
    ui_pipeline.fillQuadAlpha(input_band.panel.x, input_band.panel.y, input_band.panel.w, input_band.panel.h, panel, 0.98);
    ui_pipeline.fillQuadAlpha(input_band.top_rule.x, input_band.top_rule.y, input_band.top_rule.w, input_band.top_rule.h, line, 0.72);

    const field_bg = mixColor(bg, fg, 0.075);
    ui_pipeline.fillQuadAlpha(layout.field_x, layout.field_y, layout.field_w, layout.field_h, field_bg, 0.95);
    ui_pipeline.fillQuadAlpha(layout.field_x, layout.field_y, layout.field_w, 1, mixColor(bg, accent, 0.38), 0.6);

    ui_pipeline.beginClip(.{ .x = layout.field_x, .y = layout.field_y, .w = layout.field_w, .h = layout.field_h });

    if (input_text.len == 0) {
        session.input_scroll_row = 0;
        const placeholder = if (session.agent_enabled) "Ask Agent" else "Ask Copilot";
        _ = titlebar.renderTextLimited(
            placeholder,
            layout.text_x,
            layout.field_y + (layout.field_h - font.g_titlebar_cell_height) / 2,
            mixColor(bg, fg, 0.42),
            layout.text_w,
        );
    } else {
        if (session.input_select_all) {
            ui_pipeline.fillQuadAlpha(
                layout.field_x + 8,
                layout.field_y + 8,
                @max(1.0, layout.field_w - 16),
                @max(1.0, layout.field_h - 16),
                accent,
                0.22,
            );
        }
        const cursor = inputCursorRect(input_text, session.inputCursorLocked(), layout.text_x, layout.text_w);
        const visible_rows = inputVisibleRowsForField(layout.field_h);
        const total_rows = countWrappedLines(input_text, layout.text_w);
        const max_first_row = if (total_rows > visible_rows) total_rows - visible_rows else 0;
        var first_row = @min(session.input_scroll_row, max_first_row);
        if (session.input_scroll_follow_cursor) {
            if (cursor.row < first_row) {
                first_row = cursor.row;
            } else if (cursor.row >= first_row + visible_rows) {
                first_row = cursor.row - visible_rows + 1;
            }
        }
        first_row = @min(first_row, max_first_row);
        session.input_scroll_row = first_row;
        const text_start = wrappedByteOffsetForLine(input_text, layout.text_w, first_row);
        renderWrappedText(
            input_text[text_start..],
            null,
            layout.text_x,
            window_height - layout.field_y - layout.field_h + composer_layout.Field.pad_top,
            layout.text_w,
            lineHeight(),
            fg,
            window_height,
            .{ .top_px = -std.math.inf(f32), .bottom_px = window_height - layout.field_y },
        );
        renderInputScrollbar(layout, total_rows, visible_rows, first_row);
    }
    // The composer stays editable while a request runs: typing queues the next
    // prompt or answers a pending ask_user question, so keep the caret.
    if (AppWindow.g_cursor_blink_visible) {
        const cursor = inputCursorRect(input_text, session.inputCursorLocked(), layout.text_x, layout.text_w);
        const visible_rows = inputVisibleRowsForField(layout.field_h);
        const total_rows = countWrappedLines(input_text, layout.text_w);
        const max_first_row = if (total_rows > visible_rows) total_rows - visible_rows else 0;
        const first_row = @min(session.input_scroll_row, max_first_row);
        if (cursor.row >= first_row) {
            const row = cursor.row - first_row;
            if (row < visible_rows) {
                const field_top_px = window_height - layout.field_y - layout.field_h;
                const cursor_top_px = field_top_px + composer_layout.Field.pad_top + @as(f32, @floatFromInt(row)) * lineHeight();
                const cursor_y = window_height - cursor_top_px - font.g_titlebar_cell_height;
                ui_pipeline.fillQuad(cursor.x, cursor_y, 1, font.g_titlebar_cell_height, accent);
            }
        }
    }
    ui_pipeline.endClip();
    renderPendingImageBadge(session, layout, bg, fg, accent);

    const approval = session.approvalView();
    const approval_h: f32 = if (approval) |view| approvalCardHeight(view) + APPROVAL_GAP else 0;
    // A pending question shares the footer slot with approval; they are mutually
    // exclusive (the worker blocks on one tool at a time), so at most one is set.
    const question = if (approval == null) session.questionView() else null;
    const question_h: f32 = if (question) |view| questionCardHeight(view, w - LINE_PAD_X * 2) + APPROVAL_GAP else 0;
    const card_footer_h = approval_h + question_h;

    const transcript_viewport = ai_chat_layout.transcriptViewport(frame, window_height, input_h, card_footer_h, LINE_PAD_X, 18);
    const transcript_top = transcript_viewport.transcript_top_px;
    const transcript_h = transcript_viewport.clip.h;
    const content_w = transcript_viewport.content_w;
    const content_x = transcript_viewport.content_x;
    const viewport_bottom_top_px = transcript_viewport.viewport_bottom_top_px;

    g_measure.cache.beginPass();
    g_measure.in_pass = true;
    defer endMeasurePass();
    const content_h = measureTranscript(session.messages.items, content_w);
    const max_scroll = @max(0.0, content_h - transcript_h);
    session.scroll_px = @min(session.scroll_px, max_scroll);

    ui_pipeline.beginClip(.{
        .x = transcript_viewport.clip.x,
        .y = transcript_viewport.clip.y,
        .w = transcript_viewport.clip.w,
        .h = transcript_viewport.clip.h,
    });

    const gravity_offset = @max(0.0, transcript_h - content_h);
    const palette = markdownPalette(bg, fg, accent);
    const transcript_selected = session.transcript_select_all;
    const band: transcript_wrap.Band = .{ .top_px = transcript_top, .bottom_px = viewport_bottom_top_px };
    var cursor_top = transcript_top + gravity_offset - session.scroll_px;

    for (session.messages.items, 0..) |msg, message_index| {
        const metrics = measuredBlock(session.messages.items, message_index, content_w);
        const block_h = metrics.block_h;
        if (rendersAsCard(msg)) {
            if (sectionVisible(cursor_top, block_h, transcript_top, viewport_bottom_top_px)) {
                switch (toolGroupPosition(session.messages.items, message_index)) {
                    .hidden => {},
                    .header => renderToolGroupHeader(session.messages.items, message_index, content_x, cursor_top, content_w, window_height, transcript_selected),
                    .expanded_first => {
                        renderToolGroupHeader(session.messages.items, message_index, content_x, cursor_top, content_w, window_height, transcript_selected);
                        const card_top = cursor_top + detailHeaderHeight() + GROUP_HEADER_GAP;
                        renderToolCard(msg, content_x, card_top, content_w, toolCardHeight(msg, content_w), window_height, transcript_selected, band);
                    },
                    .none, .expanded_member => renderToolCard(msg, content_x, cursor_top, content_w, block_h, window_height, transcript_selected, band),
                }
            }
        } else if (sectionVisible(cursor_top, block_h, transcript_top, viewport_bottom_top_px)) {
            const selection_range = if (session.transcript_selection) |selection|
                selection.rangeForMessage(message_index)
            else
                null;
            renderMessageBubble(
                session,
                message_index,
                msg.role,
                msg.content,
                content_x,
                cursor_top,
                content_w,
                block_h,
                window_height,
                transcript_selected,
                selection_range,
                palette,
                transcript_viewport.clip,
                band,
            );
        }
        cursor_top += block_h;

        if (msg.reasoning) |reasoning| {
            if (reasoning.len > 0) {
                const r_h = metrics.reasoning_h;
                if (sectionVisible(cursor_top, r_h, transcript_top, viewport_bottom_top_px)) {
                    renderReasoningCard(reasoning, msg.reasoning_collapsed, content_x, cursor_top, content_w, r_h, window_height, transcript_selected, band);
                }
                cursor_top += r_h;
            }
        }

        if (msg.usage_footer) |footer| {
            if (footer.len > 0) {
                const footer_h = metrics.footer_h;
                if (sectionVisible(cursor_top, footer_h, transcript_top, viewport_bottom_top_px)) {
                    renderUsageFooter(footer, content_x, cursor_top, content_w, footer_h, window_height, band);
                }
                cursor_top += footer_h;
            }
        }

        cursor_top += metrics.gap;
    }

    ui_pipeline.endClip();

    renderTranscriptScrollbar(session, x, w, transcript_top, transcript_h, content_h, window_height);

    if (approval) |view| {
        renderApprovalCard(view, x + LINE_PAD_X, input_h + APPROVAL_GAP, w - LINE_PAD_X * 2, approvalCardHeight(view));
    } else if (question) |view| {
        renderQuestionCard(session, view, x + LINE_PAD_X, input_h + APPROVAL_GAP, w - LINE_PAD_X * 2, questionCardHeight(view, w - LINE_PAD_X * 2));
    }
    if (session.queue_open) {
        renderPromptQueuePanel(session, layout);
    } else if (session.rewind_open) {
        renderRewindPicker(session, layout);
    } else {
        renderComposerSuggestions(session, layout, window_width, header_y);
    }
}

pub fn interactionHitTest(
    session: *ai_chat.Session,
    xpos: f64,
    ypos: f64,
    window_width: f32,
    window_height: f32,
    titlebar_offset: f32,
    chat_x: f32,
    chat_w: f32,
) ?HitTarget {
    _ = window_width;
    const x = @round(chat_x);
    const w = @round(@max(1.0, chat_w));
    if (w <= 1) return null;

    session.mutex.lock();
    defer session.mutex.unlock();

    const approval = session.approvalView();
    const approval_h: f32 = if (approval) |view| approvalCardHeight(view) + APPROVAL_GAP else 0;
    const question = if (approval == null) session.questionView() else null;
    const question_h: f32 = if (question) |view| questionCardHeight(view, w - LINE_PAD_X * 2) + APPROVAL_GAP else 0;
    const input_h = inputLayout(x, w, session.input()).input_h;
    const transcript_top = titlebar_offset + HEADER_H + 18;
    const transcript_bottom = input_h + approval_h + question_h + 18;
    const transcript_h = @max(1.0, window_height - transcript_top - transcript_bottom);
    const viewport_bottom_top_px = window_height - transcript_bottom;
    const content_w = w - LINE_PAD_X * 2;
    const content_x = x + LINE_PAD_X;

    const px: f32 = @floatCast(xpos);
    const py: f32 = @floatCast(ypos);

    // Presses on the question card's text start a selection (option rows
    // still answer on a plain click, see question_select.State.finish).
    if (question) |qv| {
        const card_y = input_h + APPROVAL_GAP; // y-up bottom edge, matches the renderer
        if (questionScrollbarGeometry(qv, content_x, card_y, content_w, window_height)) |geo| {
            if (geo.hit(px, py)) |grab_offset| return .{ .question_scrollbar = .{
                .drag_offset_px = grab_offset,
                .generation = qv.generation,
            } };
        }
        if (questionTextAt(qv, content_x, card_y, content_w, window_height, px, py, false)) |hit| return .{ .question_text = hit };
    }

    const content_h = transcriptContentHeight(session.messages.items, content_w);

    const scroll_px = @min(session.scroll_px, @max(0.0, content_h - transcript_h));
    const gravity_offset = @max(0.0, transcript_h - content_h);
    var cursor_top = transcript_top + gravity_offset - scroll_px;

    for (session.messages.items, 0..) |msg, message_index| {
        const block_h = messageBlockHeight(session.messages.items, message_index, content_w);
        if (rendersAsCard(msg)) {
            if (sectionVisible(cursor_top, block_h, transcript_top, viewport_bottom_top_px)) {
                switch (toolGroupPosition(session.messages.items, message_index)) {
                    .hidden => {},
                    .header => {
                        const header_rect = detailHeaderRect(content_x, cursor_top, content_w);
                        if (pointInRect(px, py, header_rect)) return .{ .toggle_tool_group = message_index };
                    },
                    .expanded_first => {
                        const group_rect = detailHeaderRect(content_x, cursor_top, content_w);
                        if (pointInRect(px, py, group_rect)) return .{ .toggle_tool_group = message_index };
                        const card_top = cursor_top + detailHeaderHeight() + GROUP_HEADER_GAP;
                        const copy_rect = detailCopyButtonRect(content_x, card_top, content_w);
                        if (pointInRect(px, py, copy_rect)) return .{ .copy_message = message_index };
                        const header_rect = detailHeaderRect(content_x, card_top, content_w);
                        if (pointInRect(px, py, header_rect)) return .{ .toggle_tool = message_index };
                    },
                    .none, .expanded_member => {
                        const copy_rect = detailCopyButtonRect(content_x, cursor_top, content_w);
                        if (pointInRect(px, py, copy_rect)) return .{ .copy_message = message_index };
                        const header_rect = detailHeaderRect(content_x, cursor_top, content_w);
                        if (pointInRect(px, py, header_rect)) return .{ .toggle_tool = message_index };
                    },
                }
            }
        } else if (sectionVisible(cursor_top, block_h, transcript_top, viewport_bottom_top_px)) {
            const rect = copyButtonRect(msg.role, content_x, cursor_top, content_w);
            if (pointInRect(px, py, rect)) return .{ .copy_message = message_index };
            if (msg.role == .assistant) {
                const bubble = bubbleGeometry(msg.role, content_x, content_w);
                const body_x = bubble.x + BUBBLE_PAD_X;
                const body_top = cursor_top + BUBBLE_PAD_Y + lineHeight();
                const body_w = @max(1.0, bubble.w - BUBBLE_PAD_X * 2);
                var hctx = BlockHitCtx{ .px = px, .py = py, .message_index = message_index };
                forEachCopyBlock(msg.content, body_x, body_top, body_w, std.math.inf(f32), &hctx, checkBlockHit);
                if (hctx.hit) |h| return h;
            }
        }
        cursor_top += block_h;

        if (msg.reasoning) |reasoning| {
            if (reasoning.len > 0) {
                const r_h = reasoningCardHeight(msg, content_w);
                if (sectionVisible(cursor_top, r_h, transcript_top, viewport_bottom_top_px)) {
                    const header_rect = detailHeaderRect(content_x, cursor_top, content_w);
                    if (pointInRect(px, py, header_rect)) return .{ .toggle_reasoning = message_index };
                }
                cursor_top += r_h;
            }
        }
        if (msg.usage_footer) |footer| {
            if (footer.len > 0) cursor_top += usageFooterHeight(footer, content_w);
        }
        cursor_top += blockGapAfter(session.messages.items, message_index);
    }

    return null;
}

pub fn transcriptTextHitTest(
    session: *ai_chat.Session,
    xpos: f64,
    ypos: f64,
    window_width: f32,
    window_height: f32,
    titlebar_offset: f32,
    chat_x: f32,
    chat_w: f32,
) ?TranscriptTextHit {
    _ = window_width;
    const x = @round(chat_x);
    const w = @round(@max(1.0, chat_w));
    if (w <= 1) return null;

    session.mutex.lock();
    defer session.mutex.unlock();

    const approval = session.approvalView();
    const approval_h: f32 = if (approval) |view| approvalCardHeight(view) + APPROVAL_GAP else 0;
    const question_h: f32 = if (approval == null) (if (session.questionView()) |view| questionCardHeight(view, w - LINE_PAD_X * 2) + APPROVAL_GAP else 0) else 0;
    const input_h = inputLayout(x, w, session.input()).input_h;
    const transcript_top = titlebar_offset + HEADER_H + 18;
    const transcript_bottom = input_h + approval_h + question_h + 18;
    const transcript_h = @max(1.0, window_height - transcript_top - transcript_bottom);
    const viewport_bottom_top_px = window_height - transcript_bottom;
    const content_w = w - LINE_PAD_X * 2;
    const content_x = x + LINE_PAD_X;

    const content_h = transcriptContentHeight(session.messages.items, content_w);

    const scroll_px = @min(session.scroll_px, @max(0.0, content_h - transcript_h));
    const gravity_offset = @max(0.0, transcript_h - content_h);
    const px: f32 = @floatCast(xpos);
    const py: f32 = @floatCast(ypos);
    var cursor_top = transcript_top + gravity_offset - scroll_px;

    for (session.messages.items, 0..) |msg, message_index| {
        const block_h = messageBlockHeight(session.messages.items, message_index, content_w);
        if (msg.role == .assistant and sectionVisible(cursor_top, block_h, transcript_top, viewport_bottom_top_px)) {
            const bubble = bubbleGeometry(msg.role, content_x, content_w);
            const body_x = bubble.x + BUBBLE_PAD_X;
            const body_top = cursor_top + BUBBLE_PAD_Y + lineHeight();
            const body_w = @max(1.0, bubble.w - BUBBLE_PAD_X * 2);
            const body_h = @max(1.0, block_h - BUBBLE_PAD_Y * 2 - lineHeight());
            const hit_slop: f32 = 6;
            if (px >= body_x - hit_slop and px <= body_x + body_w + hit_slop and py >= body_top and py <= body_top + body_h) {
                return .{
                    .message_index = message_index,
                    .byte_offset = byteOffsetForMarkdownPoint(session, message_index, msg.content, body_x, body_top, body_w, px, py),
                };
            }
        }
        cursor_top += block_h;

        if (msg.reasoning) |reasoning| {
            if (reasoning.len > 0) cursor_top += reasoningCardHeight(msg, content_w);
        }
        if (msg.usage_footer) |footer| {
            if (footer.len > 0) cursor_top += usageFooterHeight(footer, content_w);
        }
        cursor_top += blockGapAfter(session.messages.items, message_index);
    }

    return null;
}

pub const WideTableHit = struct {
    message_index: usize,
    table_start: usize,
    content_w: f32,
    clip_w: f32,
};

/// Overflowing markdown table under the pointer, if any. Used to pan wide
/// tables horizontally (issue #624) instead of wrapping every long cell.
pub fn wideTableAtPoint(
    session: *ai_chat.Session,
    xpos: f64,
    ypos: f64,
    window_width: f32,
    window_height: f32,
    titlebar_offset: f32,
    chat_x: f32,
    chat_w: f32,
) ?WideTableHit {
    _ = window_width;
    const x = @round(chat_x);
    const w = @round(@max(1.0, chat_w));
    if (w <= 1) return null;

    session.mutex.lock();
    defer session.mutex.unlock();

    const approval = session.approvalView();
    const approval_h: f32 = if (approval) |view| approvalCardHeight(view) + APPROVAL_GAP else 0;
    const question = if (approval == null) session.questionView() else null;
    const question_h: f32 = if (question) |view| questionCardHeight(view, w - LINE_PAD_X * 2) + APPROVAL_GAP else 0;
    const input_h = inputLayout(x, w, session.input()).input_h;
    const frame = ai_chat_layout.panelFrame(window_height, titlebar_offset, x, w, HEADER_H) orelse return null;
    const transcript_viewport = ai_chat_layout.transcriptViewport(frame, window_height, input_h, approval_h + question_h, LINE_PAD_X, 18);
    const content_w = transcript_viewport.content_w;
    const content_x = transcript_viewport.content_x;
    const transcript_top = transcript_viewport.transcript_top_px;
    const transcript_h = transcript_viewport.clip.h;
    const viewport_bottom_top_px = transcript_viewport.viewport_bottom_top_px;
    const content_h = transcriptContentHeight(session.messages.items, content_w);
    const scroll_px = @min(session.scroll_px, @max(0.0, content_h - transcript_h));
    const gravity_offset = @max(0.0, transcript_h - content_h);
    const px: f32 = @floatCast(xpos);
    const py: f32 = @floatCast(ypos);
    var cursor_top = transcript_top + gravity_offset - scroll_px;

    for (session.messages.items, 0..) |msg, message_index| {
        const block_h = messageBlockHeight(session.messages.items, message_index, content_w);
        if (msg.role == .assistant and sectionVisible(cursor_top, block_h, transcript_top, viewport_bottom_top_px)) {
            const bubble = bubbleGeometry(msg.role, content_x, content_w);
            const body_x = bubble.x + BUBBLE_PAD_X;
            const body_top = cursor_top + BUBBLE_PAD_Y + lineHeight();
            const body_w = @max(1.0, bubble.w - BUBBLE_PAD_X * 2);
            if (overflowingTableAt(msg.content, body_x, body_top, body_w, px, py)) |hit| {
                return .{
                    .message_index = message_index,
                    .table_start = hit.start,
                    .content_w = hit.content_w,
                    .clip_w = hit.clip_w,
                };
            }
        }
        cursor_top += block_h;
        if (msg.reasoning) |reasoning| {
            if (reasoning.len > 0) cursor_top += reasoningCardHeight(msg, content_w);
        }
        if (msg.usage_footer) |footer| {
            if (footer.len > 0) cursor_top += usageFooterHeight(footer, content_w);
        }
        cursor_top += blockGapAfter(session.messages.items, message_index);
    }
    return null;
}

const OverflowTableAt = struct { start: usize, content_w: f32, clip_w: f32 };

fn overflowingTableAt(text: []const u8, x: f32, top_px: f32, max_w: f32, px: f32, py: f32) ?OverflowTableAt {
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return null;
    const palette = markdownPalette(AppWindow.g_theme.background, AppWindow.g_theme.foreground, AppWindow.g_theme.cursor_color);
    var cursor: usize = 0;
    var current_top = top_px;
    var in_code = false;
    while (cursor < text.len) {
        if (!in_code and isMarkdownTableStart(text, cursor)) {
            const start = cursor;
            const end = tableBlockEnd(text, cursor);
            const table = TableLayout.init(text, start, end, max_w);
            const block_h = tableBlockHeight(text, start, end, max_w);
            if (table.overflows and px >= x and px <= x + table.clipWidth() and py >= current_top and py <= current_top + block_h) {
                return .{ .start = start, .content_w = table.width(), .clip_w = table.clipWidth() };
            }
            current_top += block_h;
            cursor = end;
            continue;
        }
        const info = nextSourceLine(text, cursor);
        cursor = info.next;
        var clean_buf: [1024]u8 = undefined;
        const prepared = prepareMarkdownLine(&clean_buf, info.line, in_code, palette);
        switch (prepared.kind) {
            .fence => {
                current_top += prepared.line_h;
                in_code = !in_code;
            },
            .blank, .rule => current_top += prepared.line_h,
            .text => current_top += plainContentHeight(prepared.text, @max(1.0, max_w - prepared.indent), prepared.line_h),
        }
    }
    return null;
}

pub fn stopButtonHitTest(
    session: *ai_chat.Session,
    xpos: f64,
    ypos: f64,
    window_width: f32,
    titlebar_offset: f32,
    chat_x: f32,
    chat_w: f32,
    compact: bool,
) bool {
    _ = window_width;
    session.mutex.lock();
    const visible = session.request_inflight;
    session.mutex.unlock();
    if (!visible) return false;

    const x = @round(chat_x);
    const w = @round(@max(1.0, chat_w));
    const rect = if (compact) statusDotRect(x, w, titlebar_offset) else stopButtonRect(x, w, titlebar_offset);
    return pointInRect(@floatCast(xpos), @floatCast(ypos), rect);
}

pub fn permissionChipHitTest(
    session: *ai_chat.Session,
    xpos: f64,
    ypos: f64,
    window_width: f32,
    titlebar_offset: f32,
    chat_x: f32,
    chat_w: f32,
    compact: bool,
) bool {
    _ = window_width;
    const x = @round(chat_x);
    const w = @round(@max(1.0, chat_w));
    session.mutex.lock();
    const shown = headerRowLocked(session, x, w, titlebar_offset, compact).show_permission;
    session.mutex.unlock();
    if (!shown) return false;
    const chip_x = headerPermissionChipX(x, w, compact);
    return pointInRect(@floatCast(xpos), @floatCast(ypos), .{
        .x = chip_x,
        .top_px = titlebar_offset + 12,
        .w = PERMISSION_CHIP_W,
        .h = PERMISSION_CHIP_H,
    });
}

/// Bounding box of the header model label (top-left of the panel), or null when
/// the label is hidden because the panel is too narrow (mirrors the render-time
/// `model_limit > 24` guard in `render`).
fn modelLabelRectLocked(session: *ai_chat.Session, x: f32, w: f32, titlebar_offset: f32, compact: bool) ?Rect {
    const model_x = x + LINE_PAD_X;
    const model_limit = headerRowLocked(session, x, w, titlebar_offset, compact).model_limit;
    if (model_limit <= 24) return null;
    const text_w = @min(measureText(session.model()), model_limit);
    return .{ .x = model_x, .top_px = titlebar_offset + 8, .w = @max(1.0, text_w), .h = 32 };
}

fn headerModeText(session: *const ai_chat.Session) []const u8 {
    return if (session.agent_enabled) "Agent" else "Chat";
}

fn headerModeSlotW(mode_text: []const u8) f32 {
    return @max(MODE_SLOT_W, titlebarTextWidth(mode_text) + 20);
}

fn headerStatusText(session: *const ai_chat.Session) []const u8 {
    return if (session.missingApiKey()) MISSING_API_KEY_ACTION_TEXT else session.status();
}

/// Header label placement shared by `render` and the header hit tests, from
/// the same measured widths the renderer draws with. In the compact sidebar a
/// stopped/error status claims the effort, mode, and permission labels' space
/// beside the dot. Assumes `session.mutex` is held.
fn headerRowLocked(session: *ai_chat.Session, x: f32, w: f32, titlebar_offset: f32, compact: bool) ai_chat_layout.HeaderRow {
    const mode_text = headerModeText(session);
    const effort_w: ?f32 = if (session.effort_levels.count > 0 and session.thinking_enabled)
        titlebarTextWidth(session.reasoningEffort())
    else
        null;
    const status: ?ai_chat_layout.StatusClaim = if (compact and session.statusKind() == .stopped) .{
        .right = statusDotRect(x, w, titlebar_offset).x - 8,
        .text_w = titlebarTextWidth(headerStatusText(session)),
    } else null;
    return ai_chat_layout.headerRow(x, .{
        .chip_x = headerPermissionChipX(x, w, compact),
        .permission_w = titlebarTextWidth(permissionDisplayName(ai_chat.agentPermission())),
        .mode_slot_w = headerModeSlotW(mode_text),
        .mode_w = titlebarTextWidth(mode_text),
        .effort_w = effort_w,
    }, status, .{
        .line_pad_x = LINE_PAD_X,
        .effort_gap = EFFORT_CHIP_GAP,
        .min_model_w = EFFORT_CHIP_MIN_MODEL_W,
    });
}

/// Reasoning-effort chip just left of the mode label, for sessions with
/// switchable levels (Magpie). Null when there is none or the header has no
/// room left for a readable model label beside it. Assumes the mutex is held.
fn effortChipRectLocked(session: *ai_chat.Session, x: f32, w: f32, titlebar_offset: f32, compact: bool) ?Rect {
    const effort_x = headerRowLocked(session, x, w, titlebar_offset, compact).effort_x orelse return null;
    return .{ .x = effort_x, .top_px = titlebar_offset + 8, .w = @max(1.0, titlebarTextWidth(session.reasoningEffort())), .h = 32 };
}

/// Click on the effort chip cycles this session to the model's next level.
pub fn effortChipHitTest(
    session: *ai_chat.Session,
    xpos: f64,
    ypos: f64,
    titlebar_offset: f32,
    chat_x: f32,
    chat_w: f32,
    compact: bool,
) bool {
    const x = @round(chat_x);
    const w = @round(@max(1.0, chat_w));
    session.mutex.lock();
    const rect = effortChipRectLocked(session, x, w, titlebar_offset, compact);
    session.mutex.unlock();
    return pointInRect(@floatCast(xpos), @floatCast(ypos), rect orelse return false);
}

pub fn modelLabelHitTest(
    session: *ai_chat.Session,
    xpos: f64,
    ypos: f64,
    window_width: f32,
    titlebar_offset: f32,
    chat_x: f32,
    chat_w: f32,
    compact: bool,
) bool {
    _ = window_width;
    const x = @round(chat_x);
    const w = @round(@max(1.0, chat_w));
    session.mutex.lock();
    const rect = modelLabelRectLocked(session, x, w, titlebar_offset, compact);
    session.mutex.unlock();
    return pointInRect(@floatCast(xpos), @floatCast(ypos), rect orelse return false);
}

pub fn missingApiKeyStatusHitTest(
    session: *ai_chat.Session,
    xpos: f64,
    ypos: f64,
    window_width: f32,
    titlebar_offset: f32,
    chat_x: f32,
    chat_w: f32,
    compact: bool,
) bool {
    _ = window_width;
    const x = @round(chat_x);
    const w = @round(@max(1.0, chat_w));
    session.mutex.lock();
    const clickable = !session.request_inflight and session.missingApiKey();
    const rect: Rect = if (!compact) wideStatusRect(x, w, titlebar_offset, MISSING_API_KEY_ACTION_TEXT) else row: {
        const row = headerRowLocked(session, x, w, titlebar_offset, true);
        break :row .{ .x = row.status_x, .top_px = titlebar_offset + 8, .w = row.status_w, .h = 32 };
    };
    session.mutex.unlock();
    if (!clickable) return false;
    return pointInRect(@floatCast(xpos), @floatCast(ypos), rect);
}

pub fn inputFieldMetricsAt(
    session: *ai_chat.Session,
    xpos: f64,
    ypos: f64,
    window_width: f32,
    window_height: f32,
    chat_x: f32,
    chat_w: f32,
) ?InputFieldMetrics {
    _ = window_width;
    const x = @round(chat_x);
    const w = @round(@max(1.0, chat_w));
    if (w <= 1) return null;

    session.mutex.lock();
    const layout = inputLayout(x, w, session.input());
    session.mutex.unlock();

    const px: f32 = @floatCast(xpos);
    const py: f32 = @floatCast(ypos);
    const field_top_px = window_height - layout.field_y - layout.field_h;
    if (px < layout.field_x or px > layout.field_x + layout.field_w) return null;
    if (py < field_top_px or py > field_top_px + layout.field_h) return null;

    return .{
        .max_cols = inputWrapColumns(w),
        .visible_rows = inputVisibleRowsForField(layout.field_h),
    };
}

/// Composer byte offset under a click, or null when it misses the input field.
/// Mirrors the paint path's wrap and scroll so the caret lands where clicked.
pub fn inputTextOffsetAt(
    session: *ai_chat.Session,
    xpos: f64,
    ypos: f64,
    window_height: f32,
    chat_x: f32,
    chat_w: f32,
) ?usize {
    const x = @round(chat_x);
    const w = @round(@max(1.0, chat_w));
    if (w <= 1) return null;

    session.mutex.lock();
    defer session.mutex.unlock();
    const text = session.input();
    const layout = inputLayout(x, w, text);

    const px: f32 = @floatCast(xpos);
    const py: f32 = @floatCast(ypos);
    const field_top_px = window_height - layout.field_y - layout.field_h;
    if (px < layout.field_x or px > layout.field_x + layout.field_w) return null;
    if (py < field_top_px or py > field_top_px + layout.field_h) return null;

    const visible_rows = inputVisibleRowsForField(layout.field_h);
    const total_rows = countWrappedLines(text, layout.text_w);
    const max_first_row = if (total_rows > visible_rows) total_rows - visible_rows else 0;
    const first_row = @min(session.input_scroll_row, max_first_row);
    const rel_y = @max(0.0, py - field_top_px - composer_layout.Field.pad_top);
    const view_row = @min(@as(usize, @intFromFloat(rel_y / lineHeight())), visible_rows - 1);
    return transcript_wrap.offsetAt(text, layout.text_w, &glyphAdvance, first_row + view_row, px - layout.text_x);
}

pub fn inputScrollbarHitTest(
    session: *ai_chat.Session,
    xpos: f64,
    ypos: f64,
    window_width: f32,
    window_height: f32,
    chat_x: f32,
    chat_w: f32,
) ?InputScrollbarHit {
    _ = window_width;
    const x = @round(chat_x);
    const w = @round(@max(1.0, chat_w));
    if (w <= 1) return null;

    session.mutex.lock();
    const layout = inputLayout(x, w, session.input());
    const total_rows = countWrappedLines(session.input(), layout.text_w);
    const visible_rows = inputVisibleRowsForField(layout.field_h);
    const first_row = session.input_scroll_row;
    session.mutex.unlock();

    const geo = inputScrollbarGeometry(layout, window_height, total_rows, visible_rows, first_row) orelse return null;
    const px: f32 = @floatCast(xpos);
    const py: f32 = @floatCast(ypos);
    if (px < geo.track_x - INPUT_SCROLLBAR_HIT_PAD or px > geo.track_x + INPUT_SCROLLBAR_W + INPUT_SCROLLBAR_HIT_PAD) return null;
    if (py < geo.track_top_px or py > geo.track_top_px + geo.track_h) return null;

    const drag_offset = if (py >= geo.thumb_top_px and py <= geo.thumb_top_px + geo.thumb_h)
        py - geo.thumb_top_px
    else
        geo.thumb_h / 2.0;

    return .{
        .drag_offset_px = drag_offset,
    };
}

pub fn inputScrollbarDragRowAt(
    session: *ai_chat.Session,
    ypos: f64,
    window_width: f32,
    window_height: f32,
    chat_x: f32,
    chat_w: f32,
    drag_offset_px: f32,
) ?InputScrollbarDrag {
    _ = window_width;
    const x = @round(chat_x);
    const w = @round(@max(1.0, chat_w));
    if (w <= 1) return null;

    session.mutex.lock();
    const layout = inputLayout(x, w, session.input());
    const total_rows = countWrappedLines(session.input(), layout.text_w);
    const visible_rows = inputVisibleRowsForField(layout.field_h);
    const first_row = session.input_scroll_row;
    session.mutex.unlock();

    const geo = inputScrollbarGeometry(layout, window_height, total_rows, visible_rows, first_row) orelse return null;
    const usable_h = @max(1.0, geo.track_h - geo.thumb_h);
    const py: f32 = @floatCast(ypos);
    const ratio = std.math.clamp((py - geo.track_top_px - drag_offset_px) / usable_h, 0.0, 1.0);
    const row_f = ratio * @as(f32, @floatFromInt(geo.max_scroll_row));

    return .{
        .row = @intFromFloat(@round(row_f)),
        .max_cols = inputWrapColumns(w),
        .visible_rows = visible_rows,
    };
}

const TranscriptLayout = struct {
    x: f32,
    w: f32,
    transcript_top: f32,
    transcript_h: f32,
    content_h: f32,
};

fn transcriptLayoutLocked(
    session: *ai_chat.Session,
    window_width: f32,
    window_height: f32,
    titlebar_offset: f32,
    chat_x: f32,
    chat_w: f32,
) ?TranscriptLayout {
    _ = window_width;
    const frame = ai_chat_layout.panelFrame(window_height, titlebar_offset, chat_x, chat_w, HEADER_H) orelse return null;
    const x = frame.x;
    const w = frame.w;

    const approval = session.approvalView();
    const approval_h: f32 = if (approval) |view| approvalCardHeight(view) + APPROVAL_GAP else 0;
    const question_h: f32 = if (approval == null) (if (session.questionView()) |view| questionCardHeight(view, w - LINE_PAD_X * 2) + APPROVAL_GAP else 0) else 0;
    const input_h = inputLayout(x, w, session.input()).input_h;
    const transcript_viewport = ai_chat_layout.transcriptViewport(frame, window_height, input_h, approval_h + question_h, LINE_PAD_X, 18);
    const content_w = transcript_viewport.content_w;

    const content_h = transcriptContentHeight(session.messages.items, content_w);

    return .{
        .x = x,
        .w = w,
        .transcript_top = transcript_viewport.transcript_top_px,
        .transcript_h = transcript_viewport.clip.h,
        .content_h = content_h,
    };
}

/// Returns the drag offset within the thumb if (xpos, ypos) is over the
/// transcript scrollbar track, else null.
pub fn transcriptScrollbarHitTest(
    session: *ai_chat.Session,
    xpos: f64,
    ypos: f64,
    window_width: f32,
    window_height: f32,
    titlebar_offset: f32,
    chat_x: f32,
    chat_w: f32,
) ?f32 {
    session.mutex.lock();
    const layout = transcriptLayoutLocked(session, window_width, window_height, titlebar_offset, chat_x, chat_w);
    const scroll_px = session.scroll_px;
    session.mutex.unlock();

    const l = layout orelse return null;
    const geo = scrollbar_model.geometry(l.x, l.w, l.transcript_top, l.transcript_h, l.content_h, scroll_px) orelse return null;
    const px: f32 = @floatCast(xpos);
    const py: f32 = @floatCast(ypos);
    if (!scrollbar_model.hitTrack(geo, px, py)) return null;
    return scrollbar_model.thumbDragOffset(geo, py);
}

/// Maps a pointer y to a target scroll_px for the transcript scrollbar.
pub fn transcriptScrollbarScrollPxAt(
    session: *ai_chat.Session,
    ypos: f64,
    window_width: f32,
    window_height: f32,
    titlebar_offset: f32,
    chat_x: f32,
    chat_w: f32,
    drag_offset: f32,
) ?f32 {
    session.mutex.lock();
    const layout = transcriptLayoutLocked(session, window_width, window_height, titlebar_offset, chat_x, chat_w);
    const scroll_px = session.scroll_px;
    session.mutex.unlock();

    const l = layout orelse return null;
    const geo = scrollbar_model.geometry(l.x, l.w, l.transcript_top, l.transcript_h, l.content_h, scroll_px) orelse return null;
    return scrollbar_model.scrollPxAt(geo, @floatCast(ypos), drag_offset);
}

/// A message rendered as a collapsible card (the detail/tool style): real tool
/// messages, and the synthetic "上文摘要" context-summary card.
fn rendersAsCard(msg: ai_chat.Message) bool {
    return msg.role == .tool or msg.is_context_summary;
}

/// Where a card message sits relative to its activity group: runs of two or
/// more adjacent groupable tool messages render as one collapsible group so a
/// long agent run costs one header row instead of one per step (issue #507).
const GroupPosition = enum {
    /// Not grouped: a bubble, a context summary, a live (auto-expanded) card,
    /// or a lone tool card.
    none,
    /// First message of a collapsed run: renders the single group header row.
    header,
    /// Non-first message of a collapsed run: renders nothing.
    hidden,
    /// First message of an expanded run: group header row plus its own card.
    expanded_first,
    /// Non-first message of an expanded run: its own card, as ungrouped.
    expanded_member,
};

fn toolGroupPosition(msgs: []const ai_chat.Message, index: usize) GroupPosition {
    if (!msgs[index].groupableTool()) return .none;
    const start = ai_chat.toolRunStart(msgs, index);
    const in_run = index > start or (index + 1 < msgs.len and msgs[index + 1].groupableTool());
    if (!in_run) return .none;
    const collapsed = msgs[start].tool_group_collapsed;
    if (index == start) return if (collapsed) .header else .expanded_first;
    return if (collapsed) .hidden else .expanded_member;
}

fn messageBlockHeight(msgs: []const ai_chat.Message, index: usize, max_w: f32) f32 {
    const msg = msgs[index];
    if (rendersAsCard(msg)) {
        return switch (toolGroupPosition(msgs, index)) {
            .header => detailHeaderHeight(),
            .hidden => 0,
            .expanded_first => detailHeaderHeight() + GROUP_HEADER_GAP + toolCardHeight(msg, max_w),
            .none, .expanded_member => toolCardHeight(msg, max_w),
        };
    }
    return bubbleHeight(msg.role, msg.content, max_w);
}

/// Gap below a message block. Hidden group members contribute no gap, so a
/// collapsed group costs exactly one header row plus one BUBBLE_GAP.
fn blockGapAfter(msgs: []const ai_chat.Message, index: usize) f32 {
    return if (toolGroupPosition(msgs, index) == .hidden) 0 else BUBBLE_GAP;
}

fn blockMetrics(msgs: []const ai_chat.Message, index: usize, content_w: f32) BlockMetrics {
    const msg = msgs[index];
    const reasoning_h: f32 = if (msg.reasoning) |reasoning|
        (if (reasoning.len > 0) reasoningCardHeight(msg, content_w) else 0)
    else
        0;
    const footer_h: f32 = if (msg.usage_footer) |footer|
        (if (footer.len > 0) usageFooterHeight(footer, content_w) else 0)
    else
        0;
    return .{
        .block_h = messageBlockHeight(msgs, index, content_w),
        .reasoning_h = reasoning_h,
        .footer_h = footer_h,
        .gap = blockGapAfter(msgs, index),
    };
}

fn addBlockHeight(content_h: f32, metrics: BlockMetrics) f32 {
    // Same accumulation order as the paint loop's cursor advance.
    return content_h + metrics.block_h + metrics.reasoning_h + metrics.footer_h + metrics.gap;
}

fn transcriptContentHeight(msgs: []const ai_chat.Message, content_w: f32) f32 {
    var content_h: f32 = 0;
    for (0..msgs.len) |i| content_h = addBlockHeight(content_h, blockMetrics(msgs, i, content_w));
    return content_h;
}

/// `transcriptContentHeight` for a paint pass: also records each message's
/// metrics so the paint loop (`measuredBlock`) does not measure them again.
fn measureTranscript(msgs: []const ai_chat.Message, content_w: f32) f32 {
    g_measure.blocks.clearRetainingCapacity();
    const allocator = AppWindow.g_allocator;
    var content_h: f32 = 0;
    for (0..msgs.len) |i| {
        const metrics = blockMetrics(msgs, i, content_w);
        content_h = addBlockHeight(content_h, metrics);
        if (allocator) |a| g_measure.blocks.append(a, metrics) catch {};
    }
    return content_h;
}

fn measuredBlock(msgs: []const ai_chat.Message, index: usize, content_w: f32) BlockMetrics {
    if (g_measure.blocks.items.len == msgs.len) return g_measure.blocks.items[index];
    return blockMetrics(msgs, index, content_w);
}

fn endMeasurePass() void {
    g_measure.in_pass = false;
    if (g_measure.cache.pass % MEASURE_SWEEP_INTERVAL != 0) return;
    const allocator = AppWindow.g_allocator orelse return;
    g_measure.cache.sweep(allocator, MEASURE_MAX_AGE);
}

/// Cache key of a whole message body, hashing it at most once per pass.
fn bodyKey(kind: transcript_wrap.Kind, text: []const u8, max_w: f32) transcript_wrap.Key {
    const metrics = titlebarMetricsKey();
    if (!g_measure.in_pass) return transcript_wrap.Key.of(kind, text, max_w, metrics);
    const addr = @intFromPtr(text.ptr);
    const slot = &g_measure.pass_hashes[(addr >> 4) % g_measure.pass_hashes.len];
    if (slot.pass != g_measure.cache.pass or slot.ptr != addr or slot.len != text.len) {
        slot.* = .{ .ptr = addr, .len = text.len, .hash = transcript_wrap.contentHash(text), .pass = g_measure.cache.pass };
    }
    return transcript_wrap.Key.init(kind, text.len, slot.hash, max_w, metrics);
}

/// Fingerprint of everything titlebar glyph advances depend on, so cached
/// wraps go stale on a UI font, size, or DPI change.
fn titlebarMetricsKey() u64 {
    const parts = [_]u64{
        font.g_titlebar_generation,
        @as(u32, @bitCast(font.g_titlebar_cell_width)),
        @as(u32, @bitCast(font.g_titlebar_cell_height)),
    };
    return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(&parts));
}

/// Wrapped-line index of a whole message body at `max_w`, cached across
/// frames. Null only when the cache cannot allocate (callers then wrap
/// uncached). The anchors stay valid until the next cache sweep.
fn wrappedIndex(text: []const u8, max_w: f32) ?transcript_wrap.Index {
    const allocator = AppWindow.g_allocator orelse return null;
    const key = bodyKey(.wrapped, text, max_w);
    if (g_measure.cache.get(key)) |entry| return entry.index;
    const index = transcript_wrap.Index.build(allocator, text, max_w, &glyphAdvance) catch return null;
    const entry = g_measure.cache.put(allocator, key, .{ .index = index }) catch {
        index.deinit(allocator);
        return null;
    };
    return entry.index;
}

/// `plainContentHeight` for a whole message body (cached).
fn bodyContentHeight(text: []const u8, max_w: f32, line_h: f32) f32 {
    const lines = if (wrappedIndex(text, max_w)) |index| index.lines else countWrappedLines(text, max_w);
    return @as(f32, @floatFromInt(@max(@as(usize, 1), lines))) * line_h;
}

fn bubbleHeight(role: ai_chat.Role, text: []const u8, max_w: f32) f32 {
    const bubble = bubbleGeometry(role, 0, max_w);
    const inner_w = @max(1.0, bubble.w - BUBBLE_PAD_X * 2);
    const body_h = if (role == .assistant)
        markdownContentHeight(text, inner_w)
    else
        bodyContentHeight(text, inner_w, lineHeight());
    return BUBBLE_PAD_Y * 2 + lineHeight() + body_h;
}

fn toolCardHeight(msg: ai_chat.Message, max_w: f32) f32 {
    const body_h = if (msg.content_collapsed)
        0
    else
        bodyContentHeight(msg.content, @max(1.0, max_w - DETAIL_PAD_X * 2), lineHeight()) + DETAIL_PAD_Y * 2;
    return detailHeaderHeight() + body_h;
}

fn reasoningCardHeight(msg: ai_chat.Message, max_w: f32) f32 {
    const reasoning = msg.reasoning orelse return 0;
    const body_h = if (msg.reasoning_collapsed)
        0
    else
        bodyContentHeight(reasoning, @max(1.0, max_w - DETAIL_PAD_X * 2), reasoningLineHeight()) + DETAIL_PAD_Y * 2;
    return detailHeaderHeight() + body_h;
}

fn usageFooterHeight(text: []const u8, max_w: f32) f32 {
    return USAGE_FOOTER_PAD_TOP + bodyContentHeight(text, @max(1.0, max_w - BUBBLE_PAD_X * 2), reasoningLineHeight());
}

fn plainContentHeight(text: []const u8, max_w: f32, line_h: f32) f32 {
    return @as(f32, @floatFromInt(@max(@as(usize, 1), countWrappedLines(text, max_w)))) * line_h;
}

/// Height of an assistant message's markdown body (cached across frames).
fn markdownContentHeight(text: []const u8, max_w: f32) f32 {
    const allocator = AppWindow.g_allocator orelse return measureMarkdownContentHeight(text, max_w);
    const key = bodyKey(.markdown, text, max_w);
    if (g_measure.cache.get(key)) |entry| return entry.height;
    const height = measureMarkdownContentHeight(text, max_w);
    _ = g_measure.cache.put(allocator, key, .{ .height = height }) catch {};
    return height;
}

fn measureMarkdownContentHeight(text: []const u8, max_w: f32) f32 {
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return lineHeight();

    const palette = markdownPalette(AppWindow.g_theme.background, AppWindow.g_theme.foreground, AppWindow.g_theme.cursor_color);
    var cursor: usize = 0;
    var total: f32 = 0;
    var in_code = false;

    while (cursor < text.len) {
        if (!in_code and isMarkdownTableStart(text, cursor)) {
            const end = tableBlockEnd(text, cursor);
            total += tableBlockHeight(text, cursor, end, max_w);
            cursor = end;
            continue;
        }

        const info = nextSourceLine(text, cursor);
        cursor = info.next;

        var clean_buf: [1024]u8 = undefined;
        const prepared = prepareMarkdownLine(&clean_buf, info.line, in_code, palette);
        switch (prepared.kind) {
            .blank => total += prepared.line_h,
            .fence => {
                total += prepared.line_h;
                in_code = !in_code;
            },
            .rule => total += prepared.line_h,
            .text => total += plainContentHeight(prepared.text, @max(1.0, max_w - prepared.indent), prepared.line_h),
        }
    }

    return @max(lineHeight(), total);
}

fn renderMessageBubble(
    session: *ai_chat.Session,
    message_index: usize,
    role: ai_chat.Role,
    text: []const u8,
    x: f32,
    top_px: f32,
    w: f32,
    h: f32,
    window_height: f32,
    selected: bool,
    selection_range: ?ai_chat.TextSelectionRange,
    palette: MarkdownPalette,
    transcript_clip: ai_chat_layout.DrawRect,
    band: transcript_wrap.Band,
) void {
    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const bubble = bubbleGeometry(role, x, w);
    const bubble_y = window_height - top_px - h;
    const is_user = role == .user;
    const bubble_bg = if (selected)
        mixColor(bg, accent, 0.30)
    else if (is_user)
        mixColor(bg, accent, 0.20)
    else
        mixColor(bg, fg, 0.07);

    ui_pipeline.fillQuadAlpha(bubble.x, bubble_y, bubble.w, h, bubble_bg, 0.92);
    ui_pipeline.fillQuadAlpha(bubble.x, bubble_y + h - 1, bubble.w, 1, if (is_user) accent else mixColor(bg, fg, 0.18), 0.55);
    if (selected) ui_pipeline.fillQuadAlpha(bubble.x, bubble_y, 3, h, accent, 0.72);

    const label_color = if (is_user) mixColor(fg, accent, 0.18) else mixColor(fg, accent, 0.05);
    _ = titlebar.renderTextLimited(role.label(), bubble.x + BUBBLE_PAD_X, bubble_y + h - BUBBLE_PAD_Y - font.g_titlebar_cell_height, label_color, bubble.w - BUBBLE_PAD_X * 2);
    renderCopyButton(copyButtonRectForBubble(bubble.x, top_px, bubble.w), window_height, selected);

    const body_x = bubble.x + BUBBLE_PAD_X;
    const body_top = top_px + BUBBLE_PAD_Y + lineHeight();
    const body_w = @max(1.0, bubble.w - BUBBLE_PAD_X * 2);
    if (role == .assistant) {
        renderMarkdownContent(
            text,
            body_x,
            body_top,
            body_w,
            window_height,
            band,
            palette,
            selection_range,
            session,
            message_index,
            transcript_clip,
        );
    } else {
        const index = wrappedIndex(text, body_w);
        renderWrappedSelection(text, index, 0, body_x, body_top, body_w, lineHeight(), selection_range, window_height, band);
        renderWrappedText(text, index, body_x, body_top, body_w, lineHeight(), fg, window_height, band);
    }
}

/// One-row summary header for an activity group (a run of tool cards):
/// "> N steps  <latest step preview>" when collapsed, "v N steps" expanded.
fn renderToolGroupHeader(msgs: []const ai_chat.Message, start: usize, x: f32, top_px: f32, w: f32, window_height: f32, selected: bool) void {
    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const h = detailHeaderHeight();
    const y = window_height - top_px - h;
    const header_bg = if (selected) mixColor(bg, accent, 0.28) else mixColor(bg, fg, 0.08);

    var end = start;
    while (end < msgs.len and msgs[end].groupableTool()) end += 1;
    const collapsed = msgs[start].tool_group_collapsed;

    ui_pipeline.fillQuadAlpha(x, y, w, h, header_bg, 0.98);
    ui_pipeline.fillQuadAlpha(x, y, DETAIL_RULE_W, h, accent, if (selected) 0.78 else 0.52);

    const arrow_x = x + DETAIL_PAD_X;
    const text_y = y + @round((h - font.g_titlebar_cell_height) / 2);
    _ = titlebar.renderTextLimited(if (collapsed) ">" else "v", arrow_x, text_y, mixColor(fg, accent, 0.16), detailArrowW());

    var title_buf: [48]u8 = undefined;
    const title = std.mem.print(&title_buf, "{d}{s}", .{ end - start, i18n.s().ai_steps_suffix }) catch i18n.s().ai_steps_suffix;
    var text_x = arrow_x + detailArrowW() + 6;
    const text_limit = x + w - DETAIL_PAD_X;
    text_x = titlebar.renderTextLimited(title, text_x, text_y, mixColor(fg, accent, 0.18), @max(24.0, text_limit - text_x)) + 10;
    if (collapsed and text_x + 12 < text_limit) {
        const meta = toolSectionMeta(msgs[end - 1].content);
        if (meta.name.len > 0 and text_x + 10 < text_limit) {
            text_x = titlebar.renderTextLimited(meta.name, text_x, text_y, mixColor(fg, accent, 0.32), @max(24.0, text_limit - text_x)) + 10;
        }
        if (meta.preview.len > 0 and text_x + 12 < text_limit) {
            _ = titlebar.renderTextLimited(meta.preview, text_x, text_y, mixColor(bg, fg, 0.58), @max(24.0, text_limit - text_x));
        }
    }
}

fn renderToolCard(msg: ai_chat.Message, x: f32, top_px: f32, w: f32, h: f32, window_height: f32, selected: bool, band: transcript_wrap.Band) void {
    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const y = window_height - top_px - h;
    const header_h = detailHeaderHeight();
    const meta = if (msg.is_context_summary) ToolSectionMeta{
        .title = i18n.s().ai_summary_card_title,
        .name = "",
        .preview = ai_model_switch.cardPreview(msg.content),
    } else if (msg.is_question_answer) ToolSectionMeta{
        .title = i18n.s().ai_question_answered,
        .preview = question_answer.answerLine(msg.content),
    } else toolSectionMeta(msg.content);
    const card_bg = if (selected) mixColor(bg, accent, 0.22) else mixColor(bg, fg, 0.055);
    const header_bg = if (selected) mixColor(bg, accent, 0.28) else mixColor(bg, fg, 0.08);
    const header_y = y + h - header_h;

    ui_pipeline.fillQuadAlpha(x, y, w, h, card_bg, 0.94);
    ui_pipeline.fillQuadAlpha(x, y + h - 1, w, 1, mixColor(bg, fg, 0.20), 0.65);
    ui_pipeline.fillQuadAlpha(x, y + h - header_h, w, header_h, header_bg, 0.98);
    ui_pipeline.fillQuadAlpha(x, y, DETAIL_RULE_W, h, accent, if (selected) 0.78 else 0.52);
    if (selected) ui_pipeline.fillQuadAlpha(x, y, 1, h, accent, 0.90);

    const arrow_x = x + DETAIL_PAD_X;
    const arrow_y = header_y + @round((header_h - font.g_titlebar_cell_height) / 2);
    _ = titlebar.renderTextLimited(if (msg.content_collapsed) ">" else "v", arrow_x, arrow_y, mixColor(fg, accent, 0.16), detailArrowW());

    var text_x = arrow_x + detailArrowW() + 6;
    const text_y = header_y + @round((header_h - font.g_titlebar_cell_height) / 2);
    const copy_rect = detailCopyButtonRect(x, top_px, w);
    renderCopyButton(copy_rect, window_height, selected);
    const header_text_limit = @max(40.0, copy_rect.x - text_x - 12);
    const title_end = titlebar.renderTextLimited(meta.title, text_x, text_y, mixColor(fg, accent, 0.18), header_text_limit);
    text_x = title_end + 8;
    if (meta.name.len > 0 and text_x + 10 < copy_rect.x) {
        text_x = titlebar.renderTextLimited(meta.name, text_x, text_y, mixColor(fg, accent, 0.32), @max(24.0, copy_rect.x - text_x - 12)) + 10;
    }
    if (msg.content_collapsed and meta.preview.len > 0 and text_x + 12 < copy_rect.x) {
        _ = titlebar.renderTextLimited(meta.preview, text_x, text_y, mixColor(bg, fg, 0.58), @max(24.0, copy_rect.x - text_x - 12));
    }

    if (!msg.content_collapsed) {
        const body_w = @max(1.0, w - DETAIL_PAD_X * 2);
        renderWrappedText(
            msg.content,
            wrappedIndex(msg.content, body_w),
            x + DETAIL_PAD_X,
            top_px + header_h + DETAIL_PAD_Y,
            body_w,
            lineHeight(),
            mixColor(bg, fg, 0.84),
            window_height,
            band,
        );
    }
}

fn renderReasoningCard(text: []const u8, collapsed: bool, x: f32, top_px: f32, w: f32, h: f32, window_height: f32, selected: bool, band: transcript_wrap.Band) void {
    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const y = window_height - top_px - h;
    const header_h = detailHeaderHeight();
    const card_bg = if (selected) mixColor(bg, accent, 0.18) else mixColor(bg, fg, 0.04);
    const header_bg = if (selected) mixColor(bg, accent, 0.22) else mixColor(bg, fg, 0.06);
    const header_y = y + h - header_h;

    ui_pipeline.fillQuadAlpha(x, y, w, h, card_bg, 0.88);
    ui_pipeline.fillQuadAlpha(x, header_y, w, header_h, header_bg, 0.96);
    ui_pipeline.fillQuadAlpha(x, y, DETAIL_RULE_W, h, accent, if (selected) 0.76 else 0.34);

    const arrow_x = x + DETAIL_PAD_X;
    const arrow_y = header_y + @round((header_h - font.g_titlebar_cell_height) / 2);
    _ = titlebar.renderTextLimited(if (collapsed) ">" else "v", arrow_x, arrow_y, mixColor(fg, accent, 0.14), detailArrowW());

    const title_x = arrow_x + detailArrowW() + 6;
    const title_y = header_y + @round((header_h - font.g_titlebar_cell_height) / 2);
    const preview = previewLine(text);
    const title_end = titlebar.renderTextLimited(i18n.s().ai_thinking_title, title_x, title_y, mixColor(fg, accent, 0.14), w * 0.3);
    if (collapsed and preview.len > 0) {
        _ = titlebar.renderTextLimited(preview, title_end + 10, title_y, mixColor(bg, fg, 0.56), @max(24.0, w - (title_end - x) - DETAIL_PAD_X - 16));
    }

    if (!collapsed) {
        const body_w = @max(1.0, w - DETAIL_PAD_X * 2);
        renderWrappedText(
            text,
            wrappedIndex(text, body_w),
            x + DETAIL_PAD_X,
            top_px + header_h + DETAIL_PAD_Y,
            body_w,
            reasoningLineHeight(),
            mixColor(bg, fg, 0.58),
            window_height,
            band,
        );
    }
}

fn renderUsageFooter(text: []const u8, x: f32, top_px: f32, w: f32, h: f32, window_height: f32, band: transcript_wrap.Band) void {
    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const body_x = x + BUBBLE_PAD_X;
    const body_w = @max(1.0, w - BUBBLE_PAD_X * 2);
    const top = top_px + USAGE_FOOTER_PAD_TOP;
    renderWrappedText(
        text,
        wrappedIndex(text, body_w),
        body_x,
        top,
        body_w,
        reasoningLineHeight(),
        mixColor(bg, fg, 0.58),
        window_height,
        band,
    );
    const y = window_height - top_px - h;
    ui_pipeline.fillQuadAlpha(body_x, y + h - 1, @max(1.0, @min(body_w, measureText(text))), 1, mixColor(bg, accent, 0.28), 0.34);
}

fn renderInputScrollbar(layout: InputLayout, total_rows: usize, visible_rows_raw: usize, first_row: usize) void {
    const geo = inputScrollbarGeometry(layout, 0, total_rows, visible_rows_raw, first_row) orelse return;

    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const track_y = @round(layout.field_y + INPUT_SCROLLBAR_PAD);
    const thumb_y = track_y + (geo.track_h - geo.thumb_h) * (1.0 - @as(f32, @floatFromInt(@min(first_row, geo.max_scroll_row))) / @as(f32, @floatFromInt(geo.max_scroll_row)));

    ui_pipeline.fillQuadAlpha(geo.track_x, track_y, INPUT_SCROLLBAR_W, geo.track_h, mixColor(bg, fg, 0.24), 0.35);
    ui_pipeline.fillQuadAlpha(geo.track_x, @round(thumb_y), INPUT_SCROLLBAR_W, geo.thumb_h, mixColor(fg, accent, 0.18), 0.72);
}

fn renderTranscriptScrollbar(
    session: *ai_chat.Session,
    x: f32,
    w: f32,
    transcript_top: f32,
    transcript_h: f32,
    content_h: f32,
    window_height: f32,
) void {
    const geo = scrollbar_model.geometry(x, w, transcript_top, transcript_h, content_h, session.scroll_px) orelse return;

    const held = g_transcript_scrollbar_hover or g_transcript_scrollbar_dragging;
    const opacity = scrollbar_model.fadeOpacity(session.scrollbar_show_time, app_io.milliTimestamp(), held);
    if (opacity <= 0.01) return;

    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const track_y = window_height - geo.track_top_px - geo.track_h;
    const thumb_y = window_height - geo.thumb_top_px - geo.thumb_h;

    ui_pipeline.fillQuadAlpha(geo.track_x, track_y, scrollbar_model.WIDTH, geo.track_h, mixColor(bg, fg, 0.18), opacity * 0.20);
    ui_pipeline.fillQuadAlpha(geo.track_x, thumb_y, scrollbar_model.WIDTH, geo.thumb_h, mixColor(bg, fg, 0.46), opacity * 0.62);
}

fn inputScrollbarGeometry(layout: InputLayout, window_height: f32, total_rows: usize, visible_rows_raw: usize, first_row_raw: usize) ?InputScrollbarGeometry {
    const visible_rows = @max(@as(usize, 1), visible_rows_raw);
    if (total_rows <= visible_rows) return null;

    const track_x = @round(layout.field_x + layout.field_w - INPUT_SCROLLBAR_PAD - INPUT_SCROLLBAR_W);
    const track_y = @round(layout.field_y + INPUT_SCROLLBAR_PAD);
    const track_h = @round(@max(1.0, layout.field_h - INPUT_SCROLLBAR_PAD * 2));
    const max_scroll = total_rows - visible_rows;
    const first_row = @min(first_row_raw, max_scroll);
    const ratio = @as(f32, @floatFromInt(first_row)) / @as(f32, @floatFromInt(max_scroll));
    const visible_ratio = @as(f32, @floatFromInt(visible_rows)) / @as(f32, @floatFromInt(total_rows));
    const thumb_h = @round(@min(track_h, @max(18.0, track_h * visible_ratio)));
    const thumb_y = @round(track_y + (track_h - thumb_h) * (1.0 - ratio));
    const track_top_px = if (window_height > 0) window_height - track_y - track_h else 0;
    const thumb_top_px = if (window_height > 0) window_height - thumb_y - thumb_h else 0;

    return .{
        .track_x = track_x,
        .track_top_px = track_top_px,
        .track_h = track_h,
        .thumb_top_px = thumb_top_px,
        .thumb_h = thumb_h,
        .max_scroll_row = max_scroll,
    };
}

fn sectionVisible(top_px: f32, h: f32, viewport_top: f32, viewport_bottom_top_px: f32) bool {
    return top_px + h >= viewport_top and top_px <= viewport_bottom_top_px;
}

fn bubbleGeometry(role: ai_chat.Role, x: f32, w: f32) BubbleGeometry {
    return ai_chat_layout.bubbleGeometry(role == .user, x, w);
}

const BubbleGeometry = ai_chat_layout.BubbleGeometry;

const Rect = ai_chat_layout.Rect;

const CopyButtonRect = Rect;

const HeaderButtonRect = Rect;

fn pointInRect(px: f32, py: f32, rect: Rect) bool {
    return ai_chat_layout.pointInRect(px, py, rect);
}

fn detailHeaderRect(x: f32, top_px: f32, w: f32) Rect {
    return ai_chat_layout.detailHeaderRect(x, top_px, w, detailHeaderHeight());
}

fn detailCopyButtonRect(x: f32, top_px: f32, w: f32) CopyButtonRect {
    return ai_chat_layout.detailCopyButtonRect(x, top_px, w, detailHeaderHeight(), DETAIL_PAD_X, COPY_BUTTON_SIZE);
}

fn copyButtonRect(role: ai_chat.Role, x: f32, top_px: f32, w: f32) CopyButtonRect {
    const bubble = bubbleGeometry(role, x, w);
    return copyButtonRectForBubble(bubble.x, top_px, bubble.w);
}

fn copyButtonRectForBubble(bubble_x: f32, top_px: f32, bubble_w: f32) CopyButtonRect {
    return ai_chat_layout.copyButtonRectForBubble(bubble_x, top_px, bubble_w, BUBBLE_PAD_X, COPY_BUTTON_SIZE, COPY_BUTTON_PAD);
}

fn permissionChipX(x: f32, w: f32) f32 {
    // Reserve a status slot that shrinks on narrow panels (the copilot sidebar)
    // so the right-anchored [mode][chip] cluster can't collapse onto the
    // left-aligned model label. On wide tabs this matches the old ~280 reserve.
    const status_reserve = @min(STATUS_SLOT_W, @max(72.0, w * 0.22));
    return ai_chat_layout.permissionChipX(x, w, LINE_PAD_X, status_reserve, PERMISSION_CHIP_GAP, PERMISSION_CHIP_W);
}

fn headerPermissionChipX(x: f32, w: f32, compact: bool) f32 {
    if (compact) {
        return ai_chat_layout.permissionChipX(
            x,
            w,
            LINE_PAD_X,
            COMPACT_STATUS_TRAILING_RESERVE,
            PERMISSION_CHIP_GAP,
            PERMISSION_CHIP_W,
        );
    }
    return permissionChipX(x, w);
}

// Clickable square centered on the status dot. When a request is in flight the
// dot is yellow and clicking this square stops it (mirrors the old stop button;
// Esc still works). Reuses the generic header-button geometry.
fn statusDotRect(x: f32, w: f32, titlebar_offset: f32) HeaderButtonRect {
    return ai_chat_layout.headerButtonRect(x, w, titlebar_offset, LINE_PAD_X + COMPACT_STATUS_TRAILING_RESERVE, STATUS_DOT_HIT, STATUS_DOT_HIT, HEADER_H);
}

// Filled disc approximated by stacked 1px scanlines (no circle primitive exists;
// the UI is quad-based). `cx`/`cy` are the center in the renderer's y-up draw
// space; `diameter` in px.
fn fillDot(cx: f32, cy: f32, diameter: f32, color: [3]f32) void {
    const r = diameter / 2;
    const r_i: i32 = @intFromFloat(@floor(r));
    var dy: i32 = -r_i;
    while (dy <= r_i) : (dy += 1) {
        const fy: f32 = @floatFromInt(dy);
        const half_w = @sqrt(@max(0.0, r * r - fy * fy));
        if (half_w < 0.5) continue;
        ui_pipeline.fillQuad(@round(cx - half_w), cy + fy, @round(half_w * 2), 1, color);
    }
}

// Wide-tab "Esc Stop" button geometry (text mode). The compact sidebar uses
// statusDotRect instead.
fn stopButtonRect(x: f32, w: f32, titlebar_offset: f32) HeaderButtonRect {
    // Fit the measured label (Retina glyphs are twice as wide), but never grow
    // over the permission label on a narrow pane.
    const label_w = @max(titlebarTextWidth("Esc Stop"), titlebarTextWidth("Stopping"));
    const permission_end = headerPermissionChipX(x, w, false) + titlebarTextWidth(permissionDisplayName(ai_chat.agentPermission())) + HEADER_LABEL_GAP;
    const room = x + w - LINE_PAD_X - permission_end;
    const button_w = @max(STOP_BUTTON_W, @min(ai_chat_layout.labelSlotWidth(STOP_BUTTON_W, label_w, STOP_LABEL_X + STOP_LABEL_PAD_R), room));
    return ai_chat_layout.stopButtonRect(x, w, titlebar_offset, LINE_PAD_X, button_w, STOP_BUTTON_H, HEADER_H);
}

fn renderStopButton(rect: HeaderButtonRect, window_height: f32, stopping: bool) void {
    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const y = window_height - rect.top_px - rect.h;
    const fill = if (stopping) mixColor(bg, fg, 0.12) else mixColor(bg, accent, 0.20);
    const stroke = if (stopping) mixColor(bg, fg, 0.42) else accent;
    ui_pipeline.fillQuadAlpha(rect.x, y, rect.w, rect.h, fill, 0.92);
    ui_pipeline.fillQuadAlpha(rect.x, y + rect.h - 1, rect.w, 1, stroke, 0.70);
    ui_pipeline.fillQuadAlpha(rect.x, y, rect.w, 1, mixColor(bg, fg, 0.20), 0.70);

    const icon_size: f32 = 8;
    const icon_x = rect.x + 12;
    const icon_y = y + @round((rect.h - icon_size) / 2);
    ui_pipeline.fillQuad(icon_x, icon_y, icon_size, icon_size, if (stopping) mixColor(bg, fg, 0.62) else mixColor(fg, accent, 0.10));

    const label = if (stopping) "Stopping" else "Esc Stop";
    _ = titlebar.renderTextLimited(label, rect.x + STOP_LABEL_X, y + @round((rect.h - font.g_titlebar_cell_height) / 2), if (stopping) mixColor(bg, fg, 0.72) else fg, rect.w - STOP_LABEL_X - STOP_LABEL_PAD_R);
}

fn wideStatusRect(x: f32, w: f32, titlebar_offset: f32, text: []const u8) Rect {
    // Wide tab: text owns the far-right corner, clamped to the space right of
    // the permission chip so it can't overlap the chip on a narrow pane. The
    // compact sidebar's status span comes from `headerRowLocked` instead.
    const right = x + w - LINE_PAD_X;
    const avail = @max(1.0, right - (headerPermissionChipX(x, w, false) + PERMISSION_CHIP_W + 12));
    const status_w = @min(@min(measureText(text), STATUS_SLOT_W), avail);
    return .{
        .x = right - status_w,
        .top_px = titlebar_offset + 8,
        .w = @max(1.0, status_w),
        .h = 32,
    };
}

fn permissionDisplayName(permission: ai_chat.AgentPermission) []const u8 {
    return switch (permission) {
        .confirm => "Ask",
        .auto => "Auto",
        .full => "Full",
    };
}

const REWIND_MAX_ROWS: usize = 8;
const REWIND_PAD_X: f32 = 14;
const REWIND_PAD_Y: f32 = 8;
const REWIND_HEADER_EXTRA: f32 = 10;
const REWIND_ROW_EXTRA: f32 = 12;

fn firstLine(text: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    return text[0..end];
}

const QUEUE_MAX_ROWS: usize = 6;

/// Prompt-queue popup above the composer (same geometry idiom as the rewind
/// picker): a header with the entry count and key hints, then one row per
/// queued prompt — index, first-line text, [img] badge for attachments — with
/// the selection highlighted and a scroll window keeping it in view. Row 0 is
/// the queue head (Enter send-now / drainPromptQueue). Esc returns the
/// selected row to the composer for editing.
fn renderPromptQueuePanel(session: *ai_chat.Session, layout: InputLayout) void {
    const entries = session.prompt_queue.entries.items;
    const total = entries.len;

    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const popup_w = @min(layout.field_w, SUGGESTION_MAX_W);
    const popup_x = layout.field_x;
    const popup_y = layout.field_y + layout.field_h + SUGGESTION_GAP;
    const header_row_h = @max(SUGGESTION_ROW_H + 2, font.g_titlebar_cell_height + REWIND_HEADER_EXTRA);
    const row_h = @max(SUGGESTION_ROW_H + 8, font.g_titlebar_cell_height + REWIND_ROW_EXTRA);
    var title_buf: [40]u8 = undefined;
    const title = std.mem.print(&title_buf, "Queued Prompts ({d})", .{total}) catch "Queued Prompts";
    const hints = "Enter send  Esc edit  Del  Alt+Up/Dn";
    const split = ai_chat_layout.popupHeaderSplit(
        popup_x,
        popup_w,
        REWIND_PAD_X,
        titlebarTextWidth(title),
        80,
        16,
    );
    const header_h = header_row_h * if (split.stacked) @as(f32, 2) else 1;
    // At least one row so an empty queue still shows its empty-state line.
    const visible = @min(@max(total, 1), QUEUE_MAX_ROWS);
    const popup_h = REWIND_PAD_Y * 2 + header_h + row_h * @as(f32, @floatFromInt(visible));
    const popup_bg = mixColor(bg, fg, 0.105);
    const border = mixColor(bg, accent, 0.36);

    ui_pipeline.fillQuadAlpha(popup_x, popup_y, popup_w, popup_h, popup_bg, 0.98);
    ui_pipeline.fillQuadAlpha(popup_x, popup_y + popup_h - 1, popup_w, 1, border, 0.78);
    ui_pipeline.fillQuadAlpha(popup_x, popup_y, popup_w, 1, mixColor(bg, fg, 0.20), 0.82);
    ui_pipeline.fillQuadAlpha(popup_x, popup_y, 1, popup_h, mixColor(bg, fg, 0.16), 0.72);
    ui_pipeline.fillQuadAlpha(popup_x + popup_w - 1, popup_y, 1, popup_h, mixColor(bg, fg, 0.16), 0.72);

    const top = popup_y + popup_h - REWIND_PAD_Y;

    const title_row_y = top - header_row_h;
    const title_text_y = title_row_y + @round((header_row_h - font.g_titlebar_cell_height) / 2);
    _ = titlebar.renderTextLimited(
        title,
        split.title_x,
        title_text_y,
        mixColor(fg, accent, 0.16),
        split.title_w,
    );
    const hint_row_y = if (split.stacked) top - header_row_h * 2 else title_row_y;
    const hint_text_y = hint_row_y + @round((header_row_h - font.g_titlebar_cell_height) / 2);
    _ = titlebar.renderTextLimited(
        hints,
        split.hint_x,
        hint_text_y,
        mixColor(bg, fg, 0.52),
        split.hint_w,
    );

    if (total == 0) {
        const row_y = top - header_h - row_h;
        const text_y = row_y + @round((row_h - font.g_titlebar_cell_height) / 2);
        _ = titlebar.renderTextLimited(
            "No queued prompts",
            popup_x + REWIND_PAD_X,
            text_y,
            mixColor(bg, fg, 0.45),
            popup_w - REWIND_PAD_X * 2,
        );
        return;
    }

    const selected = @min(session.queue_selected, total - 1);
    var lo: usize = 0;
    if (selected >= visible) lo = selected - visible + 1;
    if (lo > total - visible) lo = total - visible;

    var i = lo;
    while (i < lo + visible and i < total) : (i += 1) {
        const row = i - lo; // 0 = visual top
        const row_y = top - header_h - @as(f32, @floatFromInt(row + 1)) * row_h;
        if (i == selected) {
            ui_pipeline.fillQuadAlpha(popup_x + 5, row_y + 4, popup_w - 10, row_h - 8, mixColor(bg, accent, 0.22), 0.92);
            ui_pipeline.fillQuadAlpha(popup_x + 5, row_y + 4, 3, row_h - 8, accent, 0.82);
        }
        const entry = entries[i];
        var label_buf: [160]u8 = undefined;
        const label = std.mem.print(
            &label_buf,
            "{d}. {s}{s}",
            .{ i + 1, firstLine(entry.text), if (entry.images != null) " [img]" else "" },
        ) catch firstLine(entry.text);
        const text_y = row_y + @round((row_h - font.g_titlebar_cell_height) / 2);
        _ = titlebar.renderTextLimited(
            label,
            popup_x + REWIND_PAD_X,
            text_y,
            if (i == selected) mixColor(fg, accent, 0.14) else fg,
            popup_w - REWIND_PAD_X * 2,
        );
    }
}

fn renderRewindPicker(session: *ai_chat.Session, layout: InputLayout) void {
    var total: usize = 0;
    for (session.messages.items) |msg| {
        if (msg.role == .user) total += 1;
    }
    if (total == 0) return;

    const selected = @min(session.rewind_selected, total - 1);
    const visible = @min(total, REWIND_MAX_ROWS);

    // Recency 0 is the newest prompt. The picker displays newest-to-oldest
    // from top to bottom, matching ordinary list navigation.
    const selected_r = total - 1 - selected;
    var r_lo: usize = 0;
    if (selected_r >= visible) r_lo = selected_r - visible + 1;
    if (r_lo > total - visible) r_lo = total - visible;

    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const popup_w = @min(layout.field_w, SUGGESTION_MAX_W);
    const popup_x = layout.field_x;
    const popup_y = layout.field_y + layout.field_h + SUGGESTION_GAP;
    const header_h = @max(SUGGESTION_ROW_H + 2, font.g_titlebar_cell_height + REWIND_HEADER_EXTRA);
    const row_h = @max(SUGGESTION_ROW_H + 8, font.g_titlebar_cell_height + REWIND_ROW_EXTRA);
    const popup_h = REWIND_PAD_Y * 2 + header_h + row_h * @as(f32, @floatFromInt(visible));
    const popup_bg = mixColor(bg, fg, 0.105);
    const border = mixColor(bg, accent, 0.36);

    ui_pipeline.fillQuadAlpha(popup_x, popup_y, popup_w, popup_h, popup_bg, 0.98);
    ui_pipeline.fillQuadAlpha(popup_x, popup_y + popup_h - 1, popup_w, 1, border, 0.78);
    ui_pipeline.fillQuadAlpha(popup_x, popup_y, popup_w, 1, mixColor(bg, fg, 0.20), 0.82);
    ui_pipeline.fillQuadAlpha(popup_x, popup_y, 1, popup_h, mixColor(bg, fg, 0.16), 0.72);
    ui_pipeline.fillQuadAlpha(popup_x + popup_w - 1, popup_y, 1, popup_h, mixColor(bg, fg, 0.16), 0.72);

    const top = popup_y + popup_h - REWIND_PAD_Y;

    const title_row_y = top - header_h;
    const title_text_y = title_row_y + @round((header_h - font.g_titlebar_cell_height) / 2);
    _ = titlebar.renderTextLimited(
        "Rewind",
        popup_x + REWIND_PAD_X,
        title_text_y,
        mixColor(fg, accent, 0.16),
        popup_w - REWIND_PAD_X * 2,
    );
    _ = titlebar.renderTextLimited(
        "Enter rewind  f fork  Esc cancel",
        popup_x + REWIND_PAD_X + 104,
        title_text_y,
        mixColor(bg, fg, 0.52),
        @max(24.0, popup_w - REWIND_PAD_X * 2 - 104),
    );

    var ord: usize = 0; // 用户消息序号（0 = 最早）
    for (session.messages.items) |msg| {
        if (msg.role != .user) continue;
        const this_ord = ord;
        ord += 1;
        const r = total - 1 - this_ord; // recency：0 = 最近
        if (r < r_lo or r >= r_lo + visible) continue;
        const row = r - r_lo; // 0 = visual top
        const row_y = top - header_h - @as(f32, @floatFromInt(row + 1)) * row_h;
        if (this_ord == selected) {
            ui_pipeline.fillQuadAlpha(popup_x + 5, row_y + 4, popup_w - 10, row_h - 8, mixColor(bg, accent, 0.22), 0.92);
            ui_pipeline.fillQuadAlpha(popup_x + 5, row_y + 4, 3, row_h - 8, accent, 0.82);
        }
        const text_y = row_y + @round((row_h - font.g_titlebar_cell_height) / 2);
        _ = titlebar.renderTextLimited(
            firstLine(msg.content),
            popup_x + REWIND_PAD_X,
            text_y,
            if (this_ord == selected) mixColor(fg, accent, 0.14) else fg,
            popup_w - REWIND_PAD_X * 2,
        );
    }
}

fn renderComposerSuggestions(session: *ai_chat.Session, layout: InputLayout, window_width: f32, ceiling_y: f32) void {
    const input_text = session.input();
    const input_cursor = session.inputCursorLocked();
    const count = ai_chat.composerSuggestionCountForInput(input_text, input_cursor, session.skill_suggestions, session.custom_command_suggestions);
    if (count == 0) return;

    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const available_w = @max(layout.field_w, window_width - layout.field_x - LINE_PAD_X);
    const popup_w = @min(available_w, SUGGESTION_MAX_W);
    const popup_x = layout.field_x;
    const popup_y = layout.field_y + layout.field_h + SUGGESTION_GAP;
    const row_h = @round(@max(SUGGESTION_ROW_H, font.g_titlebar_cell_height + 14.0));
    const command_w = @min(@max(SUGGESTION_COMMAND_W, font.g_titlebar_cell_width * 16.0), popup_w * 0.58);
    const popup_bg = mixColor(bg, fg, 0.105);
    const border = mixColor(bg, accent, 0.36);
    const selected = @min(session.suggestion_selected, count - 1);

    // Detail panel: the selected item's full description, wrapped under the
    // list (capped at detail_wrap.MAX_LINES so the popup never grows unbounded).
    const detail_w = popup_w - SUGGESTION_PAD_X * 2;
    const selected_suggestion = ai_chat.composerSuggestionAtForInput(input_text, input_cursor, session.skill_suggestions, session.custom_command_suggestions, selected);
    const detail_desc: []const u8 = if (selected_suggestion) |s| s.description else "";
    const detail_line_h = lineHeight();
    const detail = if (detail_desc.len > 0 and detail_w > 0)
        detail_wrap.wrap(detail_desc, detail_w, detail_wrap.MAX_LINES, &glyphAdvance)
    else
        detail_wrap.WrapResult{ .lines = undefined, .count = 0, .truncated = false };
    const detail_content_h: f32 = @as(f32, @floatFromInt(detail.count)) * detail_line_h;
    const detail_block: f32 = if (detail.count > 0) detail_content_h + SUGGESTION_DETAIL_GAP * 2 + 1 else 0;

    // The popup grows *upward* from the input field; cap the visible rows to the
    // space below the chat header so a long skill/tool list can never overflow
    // the top of the window. Overflow scrolls to keep the selection in view.
    const avail_list_h = ceiling_y - SUGGESTION_TOP_GAP - popup_y - SUGGESTION_PAD_Y * 2 - detail_block;
    const win = ai_chat_layout.composerSuggestionWindow(count, selected, row_h, avail_list_h);
    const list_h = win.list_h;
    const popup_h = SUGGESTION_PAD_Y * 2 + list_h + detail_block;

    ui_pipeline.fillQuadAlpha(popup_x, popup_y, popup_w, popup_h, popup_bg, 0.98);
    ui_pipeline.fillQuadAlpha(popup_x, popup_y + popup_h - 1, popup_w, 1, border, 0.78);
    ui_pipeline.fillQuadAlpha(popup_x, popup_y, popup_w, 1, mixColor(bg, fg, 0.20), 0.82);
    ui_pipeline.fillQuadAlpha(popup_x, popup_y, 1, popup_h, mixColor(bg, fg, 0.16), 0.72);
    ui_pipeline.fillQuadAlpha(popup_x + popup_w - 1, popup_y, 1, popup_h, mixColor(bg, fg, 0.16), 0.72);

    const top = popup_y + popup_h - SUGGESTION_PAD_Y;
    var row: usize = 0;
    while (row < win.visible) : (row += 1) {
        const i = win.first + row;
        const row_y = top - @as(f32, @floatFromInt(row + 1)) * row_h;
        if (i == selected) {
            ui_pipeline.fillQuadAlpha(popup_x + 5, row_y + 4, popup_w - 10, row_h - 8, mixColor(bg, accent, 0.20), 0.90);
            ui_pipeline.fillQuadAlpha(popup_x + 5, row_y + 4, 3, row_h - 8, accent, 0.82);
        }
        const suggestion = ai_chat.composerSuggestionAtForInput(input_text, input_cursor, session.skill_suggestions, session.custom_command_suggestions, i) orelse continue;
        const text_y = row_y + @round((row_h - font.g_titlebar_cell_height) / 2);
        var label_buf: [160]u8 = undefined;
        const label = suggestionLabel(&label_buf, suggestion);
        _ = titlebar.renderTextLimited(
            label,
            popup_x + SUGGESTION_PAD_X,
            text_y,
            if (i == selected) mixColor(fg, accent, 0.14) else fg,
            @min(command_w, popup_w - SUGGESTION_PAD_X * 2),
        );
        const desc_x = popup_x + SUGGESTION_PAD_X + command_w + SUGGESTION_COLUMN_GAP;
        if (desc_x < popup_x + popup_w - SUGGESTION_PAD_X) {
            _ = titlebar.renderTextLimited(
                suggestion.description,
                desc_x,
                text_y,
                mixColor(bg, fg, 0.58),
                popup_x + popup_w - SUGGESTION_PAD_X - desc_x,
            );
        }
    }

    // Scrollbar shown only while the list is windowed, so the user can tell more
    // suggestions exist above/below and where the selection sits.
    if (count > win.visible and win.visible > 0) {
        const sb_w: f32 = 3;
        const sb_x = popup_x + popup_w - sb_w - 4;
        ui_pipeline.fillQuadAlpha(sb_x, top - list_h, sb_w, list_h, mixColor(bg, fg, 0.14), 0.5);
        const count_f: f32 = @floatFromInt(count);
        const vis_f: f32 = @floatFromInt(win.visible);
        const first_f: f32 = @floatFromInt(win.first);
        const thumb_h = @max(20.0, @round(list_h * vis_f / count_f));
        const max_scroll = count_f - vis_f;
        const scroll_frac = if (max_scroll > 0) first_f / max_scroll else 0;
        const thumb_top = top - (list_h - thumb_h) * scroll_frac;
        ui_pipeline.fillQuadAlpha(sb_x, thumb_top - thumb_h, sb_w, thumb_h, mixColor(bg, accent, 0.5), 0.85);
    }

    if (detail.count > 0) {
        const detail_color = mixColor(bg, fg, 0.72);
        const content_top = popup_y + SUGGESTION_PAD_Y + detail_content_h;
        const divider_y = content_top + SUGGESTION_DETAIL_GAP;
        ui_pipeline.fillQuadAlpha(popup_x + SUGGESTION_PAD_X, divider_y, detail_w, 1, mixColor(bg, fg, 0.16), 0.7);

        for (0..detail.count) |k| {
            const line_y = content_top - @as(f32, @floatFromInt(k + 1)) * detail_line_h + @round((detail_line_h - font.g_titlebar_cell_height) / 2);
            const line = detail.lines[k];
            const is_last = k + 1 == detail.count;
            // On the truncated final line, hand renderTextLimited the remaining
            // text so it clips to width and appends its own overflow ellipsis.
            const slice = if (is_last and detail.truncated)
                detail_desc[line.start..]
            else
                detail_desc[line.start..line.end];
            _ = titlebar.renderTextLimited(slice, popup_x + SUGGESTION_PAD_X, line_y, detail_color, detail_w);
        }
    }
}

fn glyphAdvance(cp: u21) f32 {
    return titlebar.titlebarGlyphAdvance(@as(u32, cp));
}

fn suggestionLabel(buf: []u8, suggestion: ai_chat.ComposerSuggestion) []const u8 {
    return switch (suggestion.kind) {
        .slash_command => suggestion.text,
        .skill => std.mem.print(buf, "${s}", .{suggestion.text}) catch suggestion.text,
    };
}

/// Height the approval card needs at the current UI font size. Must be used
/// everywhere `approval_h` reserves space so the card and the transcript above
/// it stay aligned.
fn approvalCardHeight(view: ai_chat.ApprovalView) f32 {
    return ai_chat_layout.approvalLayout(font.g_titlebar_cell_height, view.reason.len > 0).height;
}

pub const QuestionScrollbarHit = struct {
    drag_offset_px: f32,
    generation: u64,
};

pub const QuestionScrollbarDrag = struct {
    offset: f32,
    content_w: f32,
    clip_w: f32,
};

const QUESTION_MARK = "❓ ";

fn questionContentWidth(view: ai_chat.QuestionView) f32 {
    var width: f32 = 0;
    for (0..1 + @min(view.options.len, MAX_VISIBLE_QUESTION_OPTIONS)) |index| {
        var number_buf: [24]u8 = undefined;
        const row = question_select.row(view, index, &number_buf);
        var row_w: f32 = if (index == 0) titlebarTextWidth(QUESTION_MARK) else 0;
        for (row.parts) |part| row_w += titlebarTextWidth(part);
        width = @max(width, row_w);
    }
    return width;
}

/// y-up bottom edge of card row `index` (0 = question, k + 1 = option k).
fn questionRowY(lay: ai_chat_layout.QuestionLayout, card_y: f32, index: usize) f32 {
    if (index == 0) return card_y + lay.title_y;
    return card_y + lay.first_option_y - @as(f32, @floatFromInt(index - 1)) * lay.option_pitch;
}

/// x of row `index`'s first selectable glyph at the current pan offset.
fn questionRowX(view: ai_chat.QuestionView, card_x: f32, card_w: f32, index: usize) f32 {
    const clip_w = card_w - question_hscroll.TEXT_PAD * 2;
    const offset = if (clip_w > 0) table_hscroll.clampOffset(view.scroll_offset, questionContentWidth(view), clip_w) else 0;
    const text_x = card_x + question_hscroll.TEXT_PAD - offset;
    return if (index == 0) text_x + titlebarTextWidth(QUESTION_MARK) else text_x;
}

/// Question-card text under the pointer. A press must land on a row; a drag
/// (`clamp`) snaps to the nearest visible row so it can leave the card.
fn questionTextAt(view: ai_chat.QuestionView, card_x: f32, card_y: f32, card_w: f32, window_h: f32, px: f32, py: f32, clamp: bool) ?QuestionTextHit {
    const lay = questionCardLayout(view, card_w);
    const cell_h = font.g_titlebar_cell_height;
    var found: ?usize = null;
    var best: f32 = std.math.inf(f32);
    for (0..1 + lay.visible_options) |index| {
        const top_px = window_h - questionRowY(lay, card_y, index) - cell_h;
        if (clamp) {
            const distance = @abs(py - (top_px + cell_h / 2));
            if (distance < best) {
                best = distance;
                found = index;
            }
        } else if (pointInRect(px, py, .{ .x = card_x, .top_px = top_px - 2, .w = card_w, .h = cell_h + 4 })) {
            found = index;
            break;
        }
    }
    const index = found orelse return null;
    var number_buf: [24]u8 = undefined;
    const row = question_select.row(view, index, &number_buf);
    return .{
        .generation = view.generation,
        .point = .{ .row = index, .byte = question_select.byteAtX(row, px - questionRowX(view, card_x, card_w, index), &glyphAdvance) },
        .option = if (index == 0) null else index - 1,
    };
}

/// Question-card point for a selection drag, clamped to the nearest row.
pub fn questionSelectionDragAt(session: *ai_chat.Session, xpos: f64, ypos: f64, window_h: f32, chat_x: f32, chat_w: f32) ?QuestionTextHit {
    session.mutex.lock();
    defer session.mutex.unlock();
    if (session.approvalView() != null) return null;
    const view = session.questionView() orelse return null;
    const x = @round(chat_x);
    const w = @round(@max(1, chat_w));
    const input_h = inputLayout(x, w, session.input()).input_h;
    return questionTextAt(view, x + LINE_PAD_X, input_h + APPROVAL_GAP, w - LINE_PAD_X * 2, window_h, @floatCast(xpos), @floatCast(ypos), true);
}

fn questionCardLayout(view: ai_chat.QuestionView, w: f32) ai_chat_layout.QuestionLayout {
    const overflow = questionContentWidth(view) > @max(0, w - question_hscroll.TEXT_PAD * 2);
    return ai_chat_layout.questionLayoutScrollable(
        font.g_titlebar_cell_height,
        view.options.len,
        MAX_VISIBLE_QUESTION_OPTIONS,
        if (overflow) question_hscroll.TRACK_BAND_H else 0,
    );
}

fn questionCardHeight(view: ai_chat.QuestionView, w: f32) f32 {
    return questionCardLayout(view, w).height;
}

fn questionScrollbarGeometry(view: ai_chat.QuestionView, x: f32, y: f32, w: f32, window_h: f32) ?question_hscroll.Geometry {
    const lay = questionCardLayout(view, w);
    const scrollbar_y = lay.scrollbar_y orelse return null;
    return question_hscroll.geometry(
        x + question_hscroll.TEXT_PAD,
        w - question_hscroll.TEXT_PAD * 2,
        questionContentWidth(view),
        view.scroll_offset,
        window_h - y - scrollbar_y - question_hscroll.TRACK_H,
    );
}

/// Recompute geometry on each move so resizing during a drag stays clamped.
pub fn questionScrollbarDragAt(session: *ai_chat.Session, xpos: f64, window_h: f32, chat_x: f32, chat_w: f32, hit: QuestionScrollbarHit) ?QuestionScrollbarDrag {
    session.mutex.lock();
    defer session.mutex.unlock();
    if (session.approvalView() != null) return null;
    const view = session.questionView() orelse return null;
    if (view.generation != hit.generation) return null;
    const x = @round(chat_x);
    const w = @round(@max(1, chat_w));
    const input_h = inputLayout(x, w, session.input()).input_h;
    const card_w = w - LINE_PAD_X * 2;
    const geo = questionScrollbarGeometry(view, x + LINE_PAD_X, input_h + APPROVAL_GAP, card_w, window_h) orelse return null;
    return .{
        .offset = geo.offsetAt(@floatCast(xpos), hit.drag_offset_px),
        .content_w = questionContentWidth(view),
        .clip_w = card_w - question_hscroll.TEXT_PAD * 2,
    };
}

/// Render original text in pieces under a clip instead of truncating into a
/// fixed buffer. Long descriptions remain available at every pan position.
fn renderQuestionText(text: []const u8, x: f32, y: f32, color: [3]f32) f32 {
    return titlebar.renderTextLimited(text, x, y, color, titlebarTextWidth(text) + 1);
}

fn renderQuestionCard(session: *ai_chat.Session, view: ai_chat.QuestionView, x: f32, y: f32, w: f32, h: f32) void {
    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const card_bg = mixColor(bg, accent, 0.08);
    ui_pipeline.fillQuadAlpha(x, y, w, h, card_bg, 0.98);
    ui_pipeline.fillQuadAlpha(x, y + h - 1, w, 1, accent, 0.65);
    ui_pipeline.fillQuadAlpha(x, y, w, 1, mixColor(bg, fg, 0.18), 0.8);
    ui_pipeline.fillQuadAlpha(x, y, 4, h, accent, 0.85);

    const cell_h = font.g_titlebar_cell_height;
    const lay = questionCardLayout(view, w);
    for (0..lay.visible_options) |k| {
        const row_y = y + lay.first_option_y - @as(f32, @floatFromInt(k)) * lay.option_pitch;
        ui_pipeline.fillQuadAlpha(x + 12, row_y - 2, @max(0, w - 24), cell_h + 4, mixColor(bg, fg, 0.06), 0.9);
    }

    const clip_w = w - question_hscroll.TEXT_PAD * 2;
    if (clip_w > 0) {
        const offset = table_hscroll.clampOffset(view.scroll_offset, questionContentWidth(view), clip_w);
        _ = session.scrollQuestionTo(view.generation, offset, questionContentWidth(view), clip_w);
        const title_color = mixColor(fg, accent, 0.20);
        const selection_color = mixColor(bg, accent, 0.44);
        const span = session.question_select.span(view.generation);
        // Limit both edges, including negative glyph positions while panning.
        ui_pipeline.beginClip(.{ .x = x + question_hscroll.TEXT_PAD, .y = y, .w = clip_w, .h = h });
        _ = renderQuestionText(QUESTION_MARK, x + question_hscroll.TEXT_PAD - offset, y + lay.title_y, title_color);
        for (0..1 + lay.visible_options) |index| {
            const row_y = questionRowY(lay, y, index);
            const row_x = questionRowX(view, x, w, index);
            var number_buf: [24]u8 = undefined;
            const row = question_select.row(view, index, &number_buf);
            if (span) |s| if (question_select.rowRange(s, index, row.len())) |range| {
                const sel_x = question_select.xAtByte(row, range.start, &glyphAdvance);
                const sel_w = question_select.xAtByte(row, range.end, &glyphAdvance) - sel_x;
                ui_pipeline.fillQuad(row_x + sel_x, row_y - 1, @max(1.0, sel_w), cell_h + 2, selection_color);
            };
            var pen = row_x;
            for (row.parts) |part| {
                if (part.len > 0) pen = renderQuestionText(part, pen, row_y, if (index == 0) title_color else fg);
            }
            // A row cut off at either edge shows its full text on hover. Rows
            // touch (no gap between regions) so the hint does not flicker
            // while the pointer moves down the options.
            if (offset > 0 or pen > x + question_hscroll.TEXT_PAD + clip_w) {
                const gap = lay.option_pitch - cell_h;
                titlebar.offerRowHint(&row.parts, x, row_y - gap / 2, w, lay.option_pitch, y + h);
            }
        }
        ui_pipeline.endClip();
    }

    if (lay.scrollbar_y) |scrollbar_y| {
        if (question_hscroll.geometry(x + question_hscroll.TEXT_PAD, clip_w, questionContentWidth(view), view.scroll_offset, 0)) |geo| {
            ui_pipeline.fillQuadAlpha(geo.track_x, y + scrollbar_y, geo.track_w, geo.track_h, mixColor(bg, fg, 0.20), 0.75);
            ui_pipeline.fillQuadAlpha(geo.thumb_x, y + scrollbar_y, geo.thumb_w, geo.track_h, accent, 0.85);
        }
    }
    // Options past the visible rows can still be picked by typing their number.
    const hint = if (view.options.len > lay.visible_options)
        i18n.s().ai_question_hint_numbered
    else
        i18n.s().ai_question_hint;
    _ = titlebar.renderTextLimited(hint, x + 16, y + lay.hint_y, mixColor(bg, fg, 0.62), w - 32);
}

fn renderApprovalCard(view: ai_chat.ApprovalView, x: f32, y: f32, w: f32, h: f32) void {
    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const card_bg = mixColor(bg, accent, 0.08);
    ui_pipeline.fillQuadAlpha(x, y, w, h, card_bg, 0.98);
    ui_pipeline.fillQuadAlpha(x, y + h - 1, w, 1, accent, 0.65);
    ui_pipeline.fillQuadAlpha(x, y, w, 1, mixColor(bg, fg, 0.18), 0.8);
    ui_pipeline.fillQuadAlpha(x, y, 4, h, accent, 0.85);

    const lay = ai_chat_layout.approvalLayout(font.g_titlebar_cell_height, view.reason.len > 0);

    var title_buf: [256]u8 = undefined;
    const strings = i18n.s();
    const title = std.mem.print(&title_buf, "{s}{s}{s}", .{ strings.ai_approve_prefix, view.tool, strings.ai_approve_suffix }) catch view.tool;
    _ = titlebar.renderTextLimited(title, x + 16, y + lay.title_y, mixColor(fg, accent, 0.20), w - 32);
    _ = titlebar.renderTextLimited(strings.ai_approve_hint, x + 16, y + lay.hint_y, mixColor(bg, fg, 0.62), w - 32);
    if (lay.has_reason) {
        _ = titlebar.renderTextLimited(view.reason, x + 16, y + lay.reason_y, mixColor(bg, fg, 0.70), w - 32);
    }
    const command_bg = mixColor(bg, fg, 0.065);
    ui_pipeline.fillQuadAlpha(x + 12, y + lay.box_y, w - 24, lay.box_h, command_bg, 0.95);
    _ = titlebar.renderTextLimited(view.command, x + 20, y + lay.box_text_y, fg, w - 40);
}

fn renderCopyButton(rect: CopyButtonRect, window_height: f32, selected: bool) void {
    const bg = AppWindow.g_theme.background;
    const fg = AppWindow.g_theme.foreground;
    const accent = AppWindow.g_theme.cursor_color;
    const button_bg = if (selected) mixColor(bg, accent, 0.24) else mixColor(bg, fg, 0.10);
    const icon = if (selected) mixColor(fg, accent, 0.14) else mixColor(bg, fg, 0.72);
    const y = window_height - rect.top_px - rect.h;
    ui_pipeline.fillQuadAlpha(rect.x, y, rect.w, rect.h, button_bg, 0.72);

    const t: f32 = 1.3;
    const back_x = rect.x + 7;
    const back_y = y + 7;
    const front_x = rect.x + 5;
    const front_y = y + 5;
    const box_w: f32 = 9;
    const box_h: f32 = 10;
    drawOutlineRect(back_x, back_y, box_w, box_h, t, mixColor(icon, bg, 0.22));
    drawOutlineRect(front_x, front_y + 3, box_w, box_h, t, icon);
}

fn drawOutlineRect(x: f32, y: f32, w: f32, h: f32, t: f32, color: [3]f32) void {
    ui_pipeline.fillQuad(x, y + h - t, w, t, color);
    ui_pipeline.fillQuad(x, y, w, t, color);
    ui_pipeline.fillQuad(x, y, t, h, color);
    ui_pipeline.fillQuad(x + w - t, y, t, h, color);
}

const ToolSectionMeta = struct {
    title: []const u8,
    name: []const u8 = "",
    preview: []const u8 = "",
};

fn toolSectionMeta(text: []const u8) ToolSectionMeta {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, "running ")) {
        const rest = std.mem.trimStart(u8, trimmed["running ".len..], " \t");
        var end: usize = 0;
        while (end < rest.len and rest[end] != ' ' and rest[end] != '\t' and rest[end] != '\r' and rest[end] != '\n') : (end += 1) {}
        const name = rest[0..end];
        const args = rest[end..];
        // An ask_user row previews its question, not the raw JSON arguments.
        const question = if (std.mem.eql(u8, name, question_answer.TOOL_NAME)) question_answer.callQuestion(args) else null;
        return .{
            .title = i18n.s().ai_tool_call,
            .name = name,
            .preview = previewLine(question orelse args),
        };
    }
    if (std.mem.startsWith(u8, trimmed, "exit_code=") or
        std.mem.startsWith(u8, trimmed, "timed_out=") or
        std.mem.startsWith(u8, trimmed, "stdout:") or
        std.mem.startsWith(u8, trimmed, "stderr:") or
        std.mem.startsWith(u8, trimmed, "DENIED"))
    {
        return .{ .title = i18n.s().ai_tool_result, .preview = previewLine(trimmed) };
    }
    return .{ .title = i18n.s().ai_tool_update, .preview = previewLine(trimmed) };
}

fn previewLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return "";
    const end = std.mem.indexOfAny(u8, trimmed, "\r\n") orelse trimmed.len;
    return std.mem.trim(u8, trimmed[0..end], " \t");
}

const MarkdownPalette = struct {
    normal: [3]f32,
    muted: [3]f32,
    strong: [3]f32,
    accent: [3]f32,
    code_bg: [3]f32,
    heading_bg: [3]f32,
    quote_bg: [3]f32,
    table_bg: [3]f32,
    table_alt: [3]f32,
    table_border: [3]f32,
};

fn markdownPalette(bg: [3]f32, fg: [3]f32, accent: [3]f32) MarkdownPalette {
    return .{
        .normal = fg,
        .muted = mixColor(bg, fg, 0.60),
        .strong = mixColor(bg, fg, 0.96),
        .accent = mixColor(fg, accent, 0.10),
        .code_bg = mixColor(bg, fg, 0.075),
        .heading_bg = mixColor(bg, accent, 0.08),
        .quote_bg = mixColor(bg, fg, 0.05),
        .table_bg = mixColor(bg, fg, 0.055),
        .table_alt = mixColor(bg, fg, 0.08),
        .table_border = mixColor(bg, fg, 0.20),
    };
}

const MarkdownBlockKind = enum {
    blank,
    fence,
    rule,
    text,
};

const MarkdownPreparedLine = struct {
    kind: MarkdownBlockKind,
    text: []const u8 = "",
    color: [3]f32 = .{ 0.0, 0.0, 0.0 },
    indent: f32 = 0,
    line_h: f32 = 0,
    background: ?[3]f32 = null,
    left_rule: ?[3]f32 = null,
    underline: bool = false,
    fence_label: []const u8 = "",
};

fn prepareMarkdownLine(buf: *[1024]u8, raw_line: []const u8, in_code: bool, palette: MarkdownPalette) MarkdownPreparedLine {
    const base_h = lineHeight();
    const cl = md.cleanedLine(buf, raw_line, in_code);
    return switch (cl.style) {
        .blank => .{ .kind = .blank, .line_h = blankLineHeight(), .color = palette.muted },
        .fence => .{ .kind = .fence, .line_h = fenceLineHeight(), .color = palette.muted, .fence_label = cl.fence_label },
        .rule => .{ .kind = .rule, .line_h = @round(base_h * 0.78), .color = palette.muted },
        .code => .{
            .kind = .text,
            .text = cl.text,
            .color = palette.accent,
            .line_h = base_h,
            .background = palette.code_bg,
            .left_rule = palette.accent,
        },
        .heading => .{
            .kind = .text,
            .text = cl.text,
            .color = if (cl.heading_level <= 2) palette.strong else palette.normal,
            .line_h = switch (cl.heading_level) {
                1 => @round(base_h * 1.72),
                2 => @round(base_h * 1.45),
                3 => @round(base_h * 1.24),
                else => @round(base_h * 1.10),
            },
            .background = if (cl.heading_level <= 2) palette.heading_bg else null,
            .left_rule = if (cl.heading_level <= 2) palette.accent else null,
            .underline = cl.heading_level <= 2,
        },
        .quote => .{
            .kind = .text,
            .text = cl.text,
            .color = palette.muted,
            .indent = 16,
            .line_h = base_h,
            .background = palette.quote_bg,
            .left_rule = palette.accent,
        },
        .list => .{ .kind = .text, .text = cl.text, .color = palette.normal, .indent = 12, .line_h = base_h },
        .normal => .{ .kind = .text, .text = cl.text, .color = palette.normal, .line_h = base_h },
    };
}

fn renderMarkdownContent(
    text: []const u8,
    x: f32,
    top_px: f32,
    max_w: f32,
    window_height: f32,
    band: transcript_wrap.Band,
    palette: MarkdownPalette,
    selection_range: ?ai_chat.TextSelectionRange,
    session: ?*ai_chat.Session,
    message_index: usize,
    transcript_clip: ai_chat_layout.DrawRect,
) void {
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return;

    var cursor: usize = 0;
    var display_cursor: usize = 0;
    var current_top = top_px;
    var in_code = false;
    // Below this nothing can reach the transcript viewport (one line of
    // margin for glyphs overhanging their line box).
    const stop_px = band.bottom_px + lineHeight();

    while (cursor < text.len and current_top <= stop_px) {
        if (!in_code and isMarkdownTableStart(text, cursor)) {
            const table_start = cursor;
            const end = tableBlockEnd(text, cursor);
            const layout = TableLayout.init(text, table_start, end, max_w);
            const hscroll = if (session) |s|
                s.tableHScrollOffset(message_index, table_start, layout.width(), layout.clipWidth())
            else
                0;
            current_top += renderTableBlock(
                text,
                cursor,
                end,
                x,
                current_top,
                max_w,
                window_height,
                palette,
                display_cursor,
                selection_range,
                hscroll,
                transcript_clip,
            );
            display_cursor += md.tableBlockDisplayLen(text, table_start, end);
            cursor = end;
            continue;
        }

        const info = nextSourceLine(text, cursor);
        cursor = info.next;

        var clean_buf: [1024]u8 = undefined;
        const prepared = prepareMarkdownLine(&clean_buf, info.line, in_code, palette);
        switch (prepared.kind) {
            .blank => current_top += prepared.line_h,
            .fence => {
                renderMarkdownFence(prepared.fence_label, x, current_top, max_w, window_height, palette);
                current_top += prepared.line_h;
                in_code = !in_code;
            },
            .rule => {
                renderTopQuad(x, max_w, window_height, current_top + prepared.line_h * 0.42, 1, prepared.color);
                current_top += prepared.line_h;
            },
            .text => {
                const body_h = plainContentHeight(prepared.text, @max(1.0, max_w - prepared.indent), prepared.line_h);
                // Lines wholly above the viewport only advance the layout.
                if (current_top + body_h + lineHeight() >= band.top_px) {
                    if (prepared.background) |bg_color| {
                        renderTopQuad(x - 8, max_w + 16, window_height, current_top, body_h, bg_color);
                    }
                    if (prepared.left_rule) |rule_color| {
                        renderTopQuad(x - 8, DETAIL_RULE_W, window_height, current_top, body_h, rule_color);
                    }
                    if (prepared.underline) {
                        renderTopQuad(x, max_w, window_height, current_top + body_h - 3, 1, mixColor(AppWindow.g_theme.background, AppWindow.g_theme.cursor_color, 0.32));
                    }
                    renderWrappedSelection(
                        prepared.text,
                        null,
                        display_cursor,
                        x + prepared.indent,
                        current_top,
                        @max(1.0, max_w - prepared.indent),
                        prepared.line_h,
                        selection_range,
                        window_height,
                        band,
                    );
                    renderWrappedText(
                        prepared.text,
                        null,
                        x + prepared.indent,
                        current_top,
                        @max(1.0, max_w - prepared.indent),
                        prepared.line_h,
                        prepared.color,
                        window_height,
                        band,
                    );
                }
                current_top += body_h;
            },
        }
        display_cursor += prepared.text.len + 1;
    }

    forEachCopyBlock(text, x, top_px, max_w, stop_px, window_height, drawCopyBlockButton);
}

const CopyBlock = struct {
    button: Rect,
    start: usize,
    end: usize,
};

/// Walk an assistant message's markdown body and `emit` a copy-button rect plus
/// the source byte range for every code block and table. The renderer calls it
/// to draw the buttons and `interactionHitTest` calls it to detect clicks, so a
/// button the user sees and the region a click maps to come from one geometry
/// source. Vertical advance MUST stay in lockstep with markdownContentHeight /
/// renderMarkdownContent, or the buttons drift off their blocks. Blocks
/// starting below `stop_px` are not visited.
fn forEachCopyBlock(
    text: []const u8,
    x: f32,
    top_px: f32,
    max_w: f32,
    stop_px: f32,
    ctx: anytype,
    comptime emit: anytype,
) void {
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return;
    const palette = markdownPalette(AppWindow.g_theme.background, AppWindow.g_theme.foreground, AppWindow.g_theme.cursor_color);
    var cursor: usize = 0;
    var current_top = top_px;
    var in_code = false;

    while (cursor < text.len and current_top <= stop_px) {
        if (!in_code and isMarkdownTableStart(text, cursor)) {
            const start = cursor;
            const end = tableBlockEnd(text, cursor);
            const table = TableLayout.init(text, start, end, max_w);
            emit(ctx, CopyBlock{ .button = blockCopyButtonRect(x, current_top, table.clipWidth()), .start = start, .end = end });
            current_top += tableBlockHeight(text, start, end, max_w);
            cursor = end;
            continue;
        }

        const info = nextSourceLine(text, cursor);
        var clean_buf: [1024]u8 = undefined;
        const prepared = prepareMarkdownLine(&clean_buf, info.line, in_code, palette);
        switch (prepared.kind) {
            .fence => {
                if (!in_code) {
                    const range = md.codeBlockContentRange(text, cursor);
                    if (range.end > range.start) {
                        emit(ctx, CopyBlock{ .button = blockCopyButtonRect(x, current_top, max_w), .start = range.start, .end = range.end });
                    }
                }
                current_top += prepared.line_h;
                in_code = !in_code;
            },
            .blank, .rule => current_top += prepared.line_h,
            .text => current_top += plainContentHeight(prepared.text, @max(1.0, max_w - prepared.indent), prepared.line_h),
        }
        cursor = info.next;
    }
}

fn blockCopyButtonRect(x: f32, top_px: f32, block_w: f32) Rect {
    return ai_chat_layout.copyButtonRectForBlock(x, top_px, block_w, COPY_BUTTON_SIZE, BLOCK_COPY_BUTTON_PAD);
}

fn drawCopyBlockButton(window_height: f32, block: CopyBlock) void {
    renderCopyButton(block.button, window_height, false);
}

const BlockHitCtx = struct {
    px: f32,
    py: f32,
    message_index: usize,
    hit: ?HitTarget = null,
};

fn checkBlockHit(ctx: *BlockHitCtx, block: CopyBlock) void {
    if (ctx.hit != null) return;
    if (pointInRect(ctx.px, ctx.py, block.button)) {
        ctx.hit = .{ .copy_span = .{ .message_index = ctx.message_index, .start = block.start, .end = block.end } };
    }
}

fn byteOffsetForMarkdownPoint(
    session: *ai_chat.Session,
    message_index: usize,
    text: []const u8,
    x: f32,
    top_px: f32,
    max_w: f32,
    px: f32,
    py: f32,
) usize {
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return 0;
    if (py <= top_px) return 0;

    const palette = markdownPalette(AppWindow.g_theme.background, AppWindow.g_theme.foreground, AppWindow.g_theme.cursor_color);
    var cursor: usize = 0;
    var display_cursor: usize = 0;
    var current_top = top_px;
    var in_code = false;

    while (cursor < text.len) {
        if (!in_code and isMarkdownTableStart(text, cursor)) {
            const start = cursor;
            const end = tableBlockEnd(text, cursor);
            const block_h = tableBlockHeight(text, cursor, end, max_w);
            if (py < current_top + block_h) {
                const layout = TableLayout.init(text, start, end, max_w);
                const hscroll = session.tableHScrollOffset(message_index, start, layout.width(), layout.clipWidth());
                return display_cursor + tableByteOffsetForPoint(text, start, end, max_w, x, current_top, px, py, hscroll);
            }
            current_top += block_h;
            display_cursor += md.tableBlockDisplayLen(text, start, end);
            cursor = end;
            continue;
        }

        const info = nextSourceLine(text, cursor);
        cursor = info.next;

        var clean_buf: [1024]u8 = undefined;
        const prepared = prepareMarkdownLine(&clean_buf, info.line, in_code, palette);
        switch (prepared.kind) {
            .blank => {
                if (py < current_top + prepared.line_h) return display_cursor;
                current_top += prepared.line_h;
            },
            .fence => {
                if (py < current_top + prepared.line_h) return display_cursor;
                current_top += prepared.line_h;
                in_code = !in_code;
            },
            .rule => {
                if (py < current_top + prepared.line_h) return display_cursor;
                current_top += prepared.line_h;
            },
            .text => {
                const line_w = @max(1.0, max_w - prepared.indent);
                const body_h = plainContentHeight(prepared.text, line_w, prepared.line_h);
                if (py < current_top + body_h) {
                    return byteOffsetForWrappedPoint(
                        prepared.text,
                        display_cursor,
                        x + prepared.indent,
                        current_top,
                        line_w,
                        prepared.line_h,
                        px,
                        py,
                    );
                }
                current_top += body_h;
            },
        }
        display_cursor += prepared.text.len + 1;
    }

    return display_cursor;
}

fn byteOffsetForWrappedPoint(
    text: []const u8,
    base_offset: usize,
    x: f32,
    top_px: f32,
    max_w: f32,
    line_h: f32,
    px: f32,
    py: f32,
) usize {
    if (py <= top_px) return base_offset;
    var line_start: usize = 0;
    var line_width: f32 = 0;
    var i: usize = 0;
    var current_top = top_px;
    while (i < text.len) {
        if (text[i] == '\n') {
            if (py < current_top + line_h) return byteOffsetForLineX(text[line_start..i], base_offset + line_start, x, px);
            current_top += line_h;
            i += 1;
            line_start = i;
            line_width = 0;
            continue;
        }
        const item = nextCodepoint(text, i);
        if (line_width > 0 and line_width + item.advance > max_w) {
            if (py < current_top + line_h) return byteOffsetForLineX(text[line_start..i], base_offset + line_start, x, px);
            current_top += line_h;
            line_start = i;
            line_width = 0;
            continue;
        }
        line_width += item.advance;
        i += item.len;
    }
    if (py < current_top + line_h) return byteOffsetForLineX(text[line_start..i], base_offset + line_start, x, px);
    return base_offset + text.len;
}

fn byteOffsetForLineX(text: []const u8, base_offset: usize, x: f32, px: f32) usize {
    if (px <= x) return base_offset;
    var width: f32 = 0;
    var i: usize = 0;
    while (i < text.len) {
        const item = nextCodepoint(text, i);
        if (px < x + width + item.advance * 0.5) return base_offset + i;
        width += item.advance;
        i += item.len;
    }
    return base_offset + text.len;
}

fn renderMarkdownFence(label: []const u8, x: f32, top_px: f32, max_w: f32, window_height: f32, palette: MarkdownPalette) void {
    const mid_top = top_px + fenceLineHeight() * 0.55;
    renderTopQuad(x, max_w, window_height, mid_top, 1, palette.table_border);
    if (label.len > 0) {
        renderTextLine(label, x + 8, top_px, max_w - 16, palette.muted, window_height, window_height);
    }
}

/// One geometry contract for height, painting, selection and block-copy buttons.
const TableLayout = struct {
    widths: [TABLE_MAX_COLS]f32 = @splat(0),
    alignments: [TABLE_MAX_COLS]md.TableAlignment = @splat(.left),
    count: usize = 0,
    pad: f32 = TABLE_CELL_PAD_X,
    clip_w: f32 = 0,
    overflows: bool = false,

    fn init(text: []const u8, start: usize, end: usize, max_w: f32) TableLayout {
        var self: TableLayout = .{ .clip_w = @max(1.0, max_w) };
        var cells: [TABLE_MAX_COLS][]const u8 = undefined;
        const header = nextSourceLine(text, start);
        self.count = parseTableRowCells(header.line, &cells);
        if (self.count == 0) return self;
        const separator = nextSourceLine(text, header.next);
        _ = parseTableRowCells(separator.line, &cells);
        for (0..self.count) |col| self.alignments[col] = md.tableAlignment(cells[col]);
        var cursor = start;
        while (cursor < end) {
            const info = nextSourceLine(text, cursor);
            cursor = info.next;
            if (isTableSeparatorLine(info.line)) continue;
            const count = parseTableRowCells(info.line, &cells);
            self.count = @max(self.count, count);
            for (0..count) |col| {
                var scratch: [256]u8 = undefined;
                const cell = md.CellText.init(&scratch, cells[col]);
                defer cell.deinit();
                self.widths[col] = @max(self.widths[col], measureText(cell.text));
            }
        }
        const n: f32 = @floatFromInt(self.count);
        self.pad = @min(TABLE_CELL_PAD_X, @max(0, (max_w / n - 16) / 2));
        const available = @max(n, max_w - n * (self.pad * 2 + 1) - 1);
        if (self.width() > max_w) {
            // Issue #624: keep natural column widths and pan horizontally
            // instead of wrapping every long cell into a tall stack.
            self.overflows = true;
        } else {
            md.fitTableWidths(self.widths[0..self.count], available, TABLE_MIN_COL_W);
        }
        return self;
    }

    fn width(self: TableLayout) f32 {
        var total: f32 = 1;
        for (self.widths[0..self.count]) |w| total += w + self.pad * 2 + 1;
        return total;
    }

    fn clipWidth(self: TableLayout) f32 {
        return if (self.overflows) self.clip_w else self.width();
    }

    fn rowHeight(self: TableLayout, line: []const u8) f32 {
        var cells: [TABLE_MAX_COLS][]const u8 = undefined;
        const count = parseTableRowCells(line, &cells);
        var height = lineHeight();
        for (0..@min(count, self.count)) |col| {
            var scratch: [256]u8 = undefined;
            const cell = md.CellText.init(&scratch, cells[col]);
            defer cell.deinit();
            height = @max(height, plainContentHeight(cell.text, self.widths[col], lineHeight()));
        }
        return height + TABLE_CELL_PAD_Y * 2;
    }
};

/// UTF-8 wrap boundaries and alignment are shared by draw and hit-test.
const TableCellLines = struct {
    text: []const u8,
    width: f32,
    alignment: md.TableAlignment,
    cursor: usize = 0,

    const Line = struct { text: []const u8, offset: usize, inset: f32 };

    fn next(self: *TableCellLines) ?Line {
        if (self.cursor >= self.text.len) return null;
        const start = self.cursor;
        var width: f32 = 0;
        while (self.cursor < self.text.len) {
            const item = nextCodepoint(self.text, self.cursor);
            if (self.cursor > start and width + item.advance > self.width) break;
            width += item.advance;
            self.cursor += item.len;
        }
        const free = @max(0, self.width - width);
        return .{ .text = self.text[start..self.cursor], .offset = start, .inset = switch (self.alignment) {
            .left => 0,
            .center => free / 2,
            .right => free,
        } };
    }
};

fn tableBlockHeight(text: []const u8, start: usize, end: usize, max_w: f32) f32 {
    const table = TableLayout.init(text, start, end, max_w);
    var total: f32 = TABLE_TOOLBAR_H + 1;
    var cursor = start;
    while (cursor < end) {
        const info = nextSourceLine(text, cursor);
        cursor = info.next;
        if (!isTableSeparatorLine(info.line)) total += table.rowHeight(info.line);
    }
    if (table.overflows) total += table_hscroll.TRACK_H + 4;
    return total;
}

fn tableByteOffsetForPoint(text: []const u8, start: usize, end: usize, max_w: f32, x: f32, top: f32, px: f32, py: f32, hscroll: f32) usize {
    const table = TableLayout.init(text, start, end, max_w);
    const local_x = px + hscroll;
    var cursor = start;
    var row_top = top + TABLE_TOOLBAR_H;
    var offset: usize = 0;
    while (cursor < end) {
        const info = nextSourceLine(text, cursor);
        cursor = info.next;
        if (isTableSeparatorLine(info.line)) continue;
        const height = table.rowHeight(info.line);
        var cells: [TABLE_MAX_COLS][]const u8 = undefined;
        const count = parseTableRowCells(info.line, &cells);
        var cell_x = x + 1;
        for (0..count) |col| {
            if (col > 0) offset += 3;
            var scratch: [256]u8 = undefined;
            const cell = md.CellText.init(&scratch, cells[col]);
            defer cell.deinit();
            if (col < table.count) {
                const cell_w = table.widths[col] + table.pad * 2 + 1;
                if (py < row_top + height and (local_x < cell_x + cell_w or col + 1 == table.count)) {
                    var lines = TableCellLines{ .text = cell.text, .width = table.widths[col], .alignment = table.alignments[col] };
                    var line_top = row_top + TABLE_CELL_PAD_Y;
                    while (lines.next()) |line| {
                        if (py < line_top + lineHeight()) return byteOffsetForLineX(line.text, offset + line.offset, cell_x + table.pad + line.inset, local_x);
                        line_top += lineHeight();
                    }
                    return offset + cell.text.len;
                }
                cell_x += cell_w;
            }
            offset += cell.text.len;
        }
        // A GFM row may omit trailing cells. Clicking that empty area belongs
        // to this row's end, not the following row's first character.
        if (py < row_top + height) return offset;
        offset += 1;
        row_top += height;
    }
    return offset;
}

fn renderTableBlock(
    text: []const u8,
    start: usize,
    end: usize,
    x: f32,
    top_px: f32,
    max_w: f32,
    window_height: f32,
    palette: MarkdownPalette,
    base_offset: usize,
    selection_range: ?ai_chat.TextSelectionRange,
    hscroll: f32,
    transcript_clip: ai_chat_layout.DrawRect,
) f32 {
    const table = TableLayout.init(text, start, end, max_w);
    if (table.count == 0) return 0;
    const table_w = table.width();
    const clip_w = table.clipWidth();
    const block_h = tableBlockHeight(text, start, end, max_w);
    const origin_x = x - hscroll;

    const table_clip = intersectDrawRect(transcript_clip, .{
        .x = x,
        .y = window_height - top_px - block_h,
        .w = clip_w,
        .h = block_h,
    });
    if (table_clip.w > 0 and table_clip.h > 0) ui_pipeline.beginClip(pipelineRect(table_clip));

    // Give Copy its own band so it never covers the final header cell.
    renderTopQuad(origin_x, table_w, window_height, top_px, TABLE_TOOLBAR_H, palette.table_bg);
    var row_top = top_px + TABLE_TOOLBAR_H;
    var cursor = start;
    var row_index: usize = 0;
    var offset = base_offset;
    while (cursor < end) {
        const info = nextSourceLine(text, cursor);
        cursor = info.next;
        if (isTableSeparatorLine(info.line)) continue;
        const row_h = table.rowHeight(info.line);
        var cells: [TABLE_MAX_COLS][]const u8 = undefined;
        const cell_count = parseTableRowCells(info.line, &cells);
        const visible = row_top + row_h >= 0 and row_top < window_height;
        if (visible) {
            const bg = if (row_index == 0) mixColor(palette.table_bg, AppWindow.g_theme.cursor_color, 0.10) else if (row_index % 2 == 0) palette.table_bg else palette.table_alt;
            renderTopQuad(origin_x, table_w, window_height, row_top, row_h, bg);
            renderTopQuad(origin_x, table_w, window_height, row_top, 1, palette.table_border);
            renderTopQuad(origin_x, 1, window_height, row_top, row_h, palette.table_border);
        }
        var cell_x = origin_x + 1;
        for (0..table.count) |col| {
            if (col > 0 and col < cell_count) offset += 3;
            var scratch: [256]u8 = undefined;
            const cell = md.CellText.init(&scratch, if (col < cell_count) cells[col] else "");
            defer cell.deinit();
            if (visible) {
                var lines = TableCellLines{ .text = cell.text, .width = table.widths[col], .alignment = table.alignments[col] };
                var line_top = row_top + TABLE_CELL_PAD_Y;
                while (lines.next()) |line| {
                    const text_x = cell_x + table.pad + line.inset;
                    if (selection_range) |range| renderTextLineSelection(line.text, offset + line.offset, text_x, line_top, lineHeight(), range, window_height, window_height);
                    renderTextLine(line.text, text_x, line_top, table.widths[col] - line.inset, if (row_index == 0) palette.strong else palette.normal, window_height, window_height);
                    line_top += lineHeight();
                }
            }
            offset += cell.text.len;
            cell_x += table.widths[col] + table.pad * 2 + 1;
            if (visible) renderTopQuad(cell_x - 1, 1, window_height, row_top, row_h, palette.table_border);
        }
        // Preserve canonical offsets for malformed rows with extra cells.
        if (cell_count > table.count) {
            for (table.count..cell_count) |col| {
                var scratch: [256]u8 = undefined;
                const cell = md.CellText.init(&scratch, cells[col]);
                defer cell.deinit();
                offset += 3 + cell.text.len;
            }
        }
        offset += 1;
        row_top += row_h;
        row_index += 1;
    }
    renderTopQuad(origin_x, table_w, window_height, row_top, 1, palette.table_border);
    if (table_hscroll.thumb(x, clip_w, table_w, hscroll, top_px, block_h)) |thumb| {
        renderTopQuad(thumb.track_x, thumb.track_w, window_height, thumb.track_top_px, thumb.track_h, mixColor(palette.table_bg, palette.table_border, 0.45));
        renderTopQuad(thumb.x, thumb.w, window_height, thumb.track_top_px, thumb.track_h, mixColor(palette.table_border, AppWindow.g_theme.cursor_color, 0.35));
    }
    ui_pipeline.beginClip(pipelineRect(transcript_clip));
    return block_h;
}

fn pipelineRect(r: ai_chat_layout.DrawRect) ui_pipeline.Rect {
    return .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
}

fn intersectDrawRect(a: ai_chat_layout.DrawRect, b: ai_chat_layout.DrawRect) ai_chat_layout.DrawRect {
    const x1 = @max(a.x, b.x);
    const y1 = @max(a.y, b.y);
    const x2 = @min(a.x + a.w, b.x + b.w);
    const y2 = @min(a.y + a.h, b.y + b.h);
    return .{ .x = x1, .y = y1, .w = @max(0, x2 - x1), .h = @max(0, y2 - y1) };
}

fn renderWrappedSelection(
    text: []const u8,
    index: ?transcript_wrap.Index,
    base_offset: usize,
    x: f32,
    top_px: f32,
    max_w: f32,
    line_h: f32,
    selection_range: ?ai_chat.TextSelectionRange,
    window_height: f32,
    band: transcript_wrap.Band,
) void {
    const range = selection_range orelse return;
    if (range.start >= range.end) return;

    var lines = transcript_wrap.Visible.init(text, index, top_px, max_w, line_h, band, &glyphAdvance);
    while (lines.next()) |v| {
        renderTextLineSelection(text[v.line.start..v.line.end], base_offset + v.line.start, x, v.top_px, line_h, range, window_height, window_height);
    }
}

fn renderTextLineSelection(
    text: []const u8,
    base_offset: usize,
    x: f32,
    top_px: f32,
    line_h: f32,
    range: ai_chat.TextSelectionRange,
    window_height: f32,
    clip_bottom_top_px: f32,
) void {
    if (top_px + line_h < 0 or top_px > clip_bottom_top_px) return;
    const line_end = base_offset + text.len;
    const start = @max(range.start, base_offset);
    const end = @min(range.end, line_end);
    if (start >= end) return;
    const local_start = start - base_offset;
    const local_end = end - base_offset;
    const prefix_w = measureText(text[0..local_start]);
    const selected_w = @max(1.0, measureText(text[local_start..local_end]));
    const selection_color = mixColor(AppWindow.g_theme.background, AppWindow.g_theme.cursor_color, 0.44);
    renderTopQuad(x + prefix_w, selected_w, window_height, top_px + @max(0.0, (line_h - font.g_titlebar_cell_height) * 0.5) - 1, @max(1.0, font.g_titlebar_cell_height + 3), selection_color);
}

/// Paint `text` wrapped to `max_w` from `top_px`, only the lines that can
/// reach `band`. With `index` (a whole-body `wrappedIndex`) wrapping resumes
/// next to the first visible line instead of at byte 0, so a long body costs
/// its visible lines, not its length.
fn renderWrappedText(
    text: []const u8,
    index: ?transcript_wrap.Index,
    x: f32,
    top_px: f32,
    max_w: f32,
    line_h: f32,
    color: [3]f32,
    window_height: f32,
    band: transcript_wrap.Band,
) void {
    var lines = transcript_wrap.Visible.init(text, index, top_px, max_w, line_h, band, &glyphAdvance);
    while (lines.next()) |v| {
        renderTextLine(text[v.line.start..v.line.end], x, v.top_px, max_w, color, window_height, window_height);
    }
}

fn renderTextLine(text: []const u8, x: f32, top_px: f32, max_w: f32, color: [3]f32, window_height: f32, clip_bottom_top_px: f32) void {
    if (top_px + lineHeight() < 0 or top_px > clip_bottom_top_px) return;
    const y = window_height - top_px - font.g_titlebar_cell_height;
    _ = titlebar.renderTextLimited(text, x, y, color, max_w);
}

fn renderTopQuad(x: f32, w: f32, window_height: f32, top_px: f32, h: f32, color: [3]f32) void {
    const y = window_height - top_px - h;
    ui_pipeline.fillQuadAlpha(x, y, w, h, color, 0.96);
}

const CodepointItem = struct {
    len: usize,
    advance: f32,
};

fn nextCodepoint(text: []const u8, i: usize) CodepointItem {
    const first = text[i];
    const len = std.unicode.utf8ByteSequenceLength(first) catch 1;
    if (i + len > text.len) return .{ .len = 1, .advance = titlebar.titlebarGlyphAdvance('?') };
    const cp = std.unicode.utf8Decode(text[i .. i + len]) catch @as(u21, '?');
    return .{ .len = len, .advance = titlebar.titlebarGlyphAdvance(@intCast(cp)) };
}

fn countWrappedLines(text: []const u8, max_w: f32) usize {
    return transcript_wrap.countLines(text, max_w, &glyphAdvance);
}

pub fn inputLayout(panel_x: f32, panel_w: f32, text: []const u8) InputLayout {
    const field_w = composer_layout.fieldWidth(panel_w);
    const field_x = composer_layout.fieldX(panel_x, panel_w);
    const text_w = @max(1.0, composer_layout.textWidth(field_w) - INPUT_SCROLLBAR_GUTTER);
    const field_h = inputHeightForText(text, text_w) - composer_layout.Panel.pad_y * 2;
    return .{
        .input_h = field_h + composer_layout.Panel.pad_y * 2,
        .field_x = field_x,
        .field_y = composer_layout.Panel.pad_y,
        .field_w = field_w,
        .field_h = field_h,
        .text_x = field_x + composer_layout.Field.pad_x,
        .text_w = text_w,
    };
}

pub fn inputHeightForText(text: []const u8, max_w: f32) f32 {
    const rows = countWrappedLines(text, @max(1.0, max_w));
    return composer_layout.inputHeightForRows(rows, lineHeight());
}

pub fn inputVisibleRowsForField(field_h: f32) usize {
    return composer_layout.visibleRows(field_h, lineHeight());
}

pub fn inputWrapColumns(panel_w: f32) usize {
    const field_w = composer_layout.fieldWidth(panel_w);
    const text_w = composer_layout.textWidth(field_w);
    const cell_w = @max(@as(f32, 1.0), font.g_titlebar_cell_width);
    return @max(@as(usize, 1), @as(usize, @intFromFloat(@max(1.0, @floor(text_w / cell_w)))));
}

pub fn inputCursorRect(text: []const u8, cursor_raw: usize, x: f32, max_w_raw: f32) InputCursorRect {
    const max_w = @max(1.0, max_w_raw);
    const cursor = @min(cursor_raw, text.len);
    var width: f32 = 0;
    var row: usize = 0;
    var i: usize = 0;
    while (i < cursor) {
        if (text[i] == '\n') {
            row += 1;
            width = 0;
            i += 1;
            continue;
        }
        const item = nextCodepoint(text, i);
        if (width > 0 and width + item.advance > max_w) {
            row += 1;
            width = 0;
        }
        width += item.advance;
        i += item.len;
    }
    return .{ .x = x + width + 2, .row = row };
}

pub fn inputCursorX(text: []const u8, x: f32, max_w: f32) f32 {
    return inputCursorRect(text, text.len, x, max_w).x;
}

fn wrappedByteOffsetForLine(text: []const u8, max_w_raw: f32, target_row: usize) usize {
    if (target_row == 0) return 0;
    const max_w = @max(1.0, max_w_raw);
    var width: f32 = 0;
    var row: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '\n') {
            row += 1;
            i += 1;
            width = 0;
            if (row == target_row) return i;
            continue;
        }
        const item = nextCodepoint(text, i);
        if (width > 0 and width + item.advance > max_w) {
            row += 1;
            width = 0;
            if (row == target_row) return i;
        }
        width += item.advance;
        i += item.len;
    }
    return text.len;
}

fn measureText(text: []const u8) f32 {
    var width: f32 = 0;
    var i: usize = 0;
    while (i < text.len) {
        const item = nextCodepoint(text, i);
        width += item.advance;
        i += item.len;
    }
    return width;
}

fn detailHeaderHeight() f32 {
    return @round(@max(34.0, font.g_titlebar_cell_height + 12.0));
}

fn reasoningLineHeight() f32 {
    return @round(@max(21.0, font.g_titlebar_cell_height + 6.0));
}

fn blankLineHeight() f32 {
    return @round(@max(12.0, lineHeight() * 0.56));
}

fn fenceLineHeight() f32 {
    return @round(@max(16.0, lineHeight() * 0.72));
}

fn lineHeight() f32 {
    return @round(@max(23.0, font.g_titlebar_cell_height + 8.0));
}

fn mixColor(a: [3]f32, b: [3]f32, t: f32) [3]f32 {
    const clamped = @max(0.0, @min(1.0, t));
    return .{
        a[0] + (b[0] - a[0]) * clamped,
        a[1] + (b[1] - a[1]) * clamped,
        a[2] + (b[2] - a[2]) * clamped,
    };
}

test "question card measures descriptions beyond the old 320-byte row buffer" {
    const long_description = @import("../../test_data.zig").repeat("很长的选项描述 ", 80);
    const view = ai_chat.QuestionView{ .question = "Choose", .options = &.{.{ .label = "A", .description = long_description }} };
    const short = ai_chat.QuestionView{ .question = "Choose", .options = &.{.{ .label = "A" }} };
    try std.testing.expect(long_description.len > 320);
    try std.testing.expect(questionContentWidth(view) > questionContentWidth(short) * 10);
    try std.testing.expect(questionCardLayout(view, 400).scrollbar_y != null);
    try std.testing.expect(questionCardLayout(view, questionContentWidth(view) + 40).scrollbar_y == null);
    const long_question = ai_chat.QuestionView{ .question = long_description, .options = &.{} };
    try std.testing.expect(questionCardLayout(long_question, 400).scrollbar_y != null);
}

test "question scrollbar hit does not select an option and panned rows remain clickable" {
    var session = try ai_chat.Session.init(std.testing.allocator, "chat", "https://api.example.com", "key", "m1", "sys", "false", "", "false", "false");
    defer session.deinit();
    session.question_text = try std.testing.allocator.dupe(u8, "Choose");
    session.question_options = try std.testing.allocator.alloc(ai_chat.QuestionOption, 1);
    session.question_options[0] = .{
        .label = try std.testing.allocator.dupe(u8, "A"),
        .description = try std.testing.allocator.dupe(u8, @import("../../test_data.zig").repeat("long description ", 80)),
    };
    session.question_pending = true;
    const view = session.questionView().?;
    const chat_x: f32 = 20;
    const chat_w: f32 = 440;
    const card_x = chat_x + LINE_PAD_X;
    const card_w = chat_w - LINE_PAD_X * 2;
    const card_y = inputLayout(chat_x, chat_w, session.input()).input_h + APPROVAL_GAP;
    const geo = questionScrollbarGeometry(view, card_x, card_y, card_w, 900).?;
    const hit = interactionHitTest(session, geo.thumb_x + 2, geo.track_top_px + 1, 500, 900, 40, chat_x, chat_w).?;
    try std.testing.expect(hit == .question_scrollbar);
    try std.testing.expectEqual(view.generation, hit.question_scrollbar.generation);
    const drag = questionScrollbarDragAt(session, 2000, 900, chat_x, chat_w, hit.question_scrollbar).?;
    try std.testing.expect(session.scrollQuestionTo(view.generation, drag.offset, drag.content_w, drag.clip_w));
    try std.testing.expect(session.questionView() != null);
    const lay = questionCardLayout(view, card_w);
    const option_y = 900 - card_y - lay.first_option_y - font.g_titlebar_cell_height / 2;
    const option = interactionHitTest(session, card_x + 30, option_y, 500, 900, 40, chat_x, chat_w).?;
    try std.testing.expect(option == .question_text);
    try std.testing.expectEqual(@as(?usize, 0), option.question_text.option);
}

test "question card presses land on the painted option text and drags clamp to rows" {
    var session = try ai_chat.Session.init(std.testing.allocator, "chat", "https://api.example.com", "key", "m1", "sys", "false", "", "false", "false");
    defer session.deinit();
    session.question_text = try std.testing.allocator.dupe(u8, "Choose");
    session.question_options = try std.testing.allocator.alloc(ai_chat.QuestionOption, 2);
    session.question_options[0] = .{ .label = try std.testing.allocator.dupe(u8, "alpha"), .description = try std.testing.allocator.dupe(u8, "first") };
    session.question_options[1] = .{ .label = try std.testing.allocator.dupe(u8, "beta"), .description = "" };
    session.question_pending = true;
    const view = session.questionView().?;
    const chat_x: f32 = 20;
    const chat_w: f32 = 440;
    const card_x = chat_x + LINE_PAD_X;
    const card_w = chat_w - LINE_PAD_X * 2;
    const card_y = inputLayout(chat_x, chat_w, session.input()).input_h + APPROVAL_GAP;
    const lay = questionCardLayout(view, card_w);
    const window_h: f32 = 900;

    // Just right of "1. " lands at the start of "alpha" on option 0's row.
    var number_buf: [24]u8 = undefined;
    const row = question_select.row(view, 1, &number_buf);
    const px = questionRowX(view, card_x, card_w, 1) + question_select.xAtByte(row, 3, &glyphAdvance) + 0.5;
    const py = window_h - questionRowY(lay, card_y, 1) - font.g_titlebar_cell_height / 2;
    const hit = interactionHitTest(session, px, py, 500, window_h, 40, chat_x, chat_w).?;
    try std.testing.expect(hit == .question_text);
    try std.testing.expectEqual(question_select.Point{ .row = 1, .byte = 3 }, hit.question_text.point);
    try std.testing.expectEqual(@as(?usize, 0), hit.question_text.option);

    // A drag above the card reaches the question; below it, the last option.
    const above = questionSelectionDragAt(session, px, 0, window_h, chat_x, chat_w).?;
    try std.testing.expectEqual(@as(usize, 0), above.point.row);
    const below = questionSelectionDragAt(session, px, window_h, window_h, chat_x, chat_w).?;
    try std.testing.expectEqual(@as(usize, 2), below.point.row);
}

test "markdown table wrapping height and selection share cell geometry" {
    const text = "| Name | Path |\n| :--- | ---: |\n| 中文😀 | `C:/a/very/long/path/to/a/file.txt` |\n";
    const narrow = TableLayout.init(text, 0, text.len, 220);
    const wide = TableLayout.init(text, 0, text.len, 900);
    try std.testing.expect(wide.width() <= 900.01);
    try std.testing.expect(narrow.clipWidth() <= 220.01);
    if (narrow.overflows) {
        try std.testing.expect(narrow.width() > 220);
        try std.testing.expect(tableBlockHeight(text, 0, text.len, 220) < tableBlockHeight(text, 0, text.len, 900) + 40);
    } else {
        try std.testing.expect(narrow.width() <= 220.01);
        try std.testing.expect(tableBlockHeight(text, 0, text.len, 220) >= tableBlockHeight(text, 0, text.len, 900));
    }
    const header = nextSourceLine(text, 0);
    const body_top = TABLE_TOOLBAR_H + narrow.rowHeight(header.line);
    const first_cell_x: f32 = 1 + narrow.pad;
    const row_offset = md.tableRowDisplayOffsetWithin(text, 0, text.len, 1);
    try std.testing.expectEqual(row_offset, tableByteOffsetForPoint(text, 0, text.len, 220, 0, 0, first_cell_x, body_top + TABLE_CELL_PAD_Y + 1, 0));
    const second_cell_x = 1 + narrow.widths[0] + narrow.pad * 2 + 1;
    const display = try md.allocDisplayText(std.testing.allocator, text);
    defer std.testing.allocator.free(display);
    const offset = tableByteOffsetForPoint(text, 0, text.len, 220, 0, 0, second_cell_x, body_top + TABLE_CELL_PAD_Y + 1, 0);
    try std.testing.expectEqualStrings("C:/", display[offset..][0..3]);
    try std.testing.expectEqual(display.len, tableByteOffsetForPoint(text, 0, text.len, 220, 0, 0, 0, 10000, 0));
    var copy_ctx = struct {
        count: usize = 0,
        fn check(ctx: *@This(), block: CopyBlock) void {
            ctx.count += 1;
            std.debug.assert(block.start == 0 and block.end == text.len);
            std.debug.assert(block.button.top_px + block.button.h <= TABLE_TOOLBAR_H);
        }
    }{};
    forEachCopyBlock(text, 0, 0, 220, std.math.inf(f32), &copy_ctx, @TypeOf(copy_ctx).check);
    try std.testing.expectEqual(@as(usize, 1), copy_ctx.count);
    const sparse = "| Name | Path |\n| --- | --- |\n| short\n| next | value |\n";
    const sparse_table = TableLayout.init(sparse, 0, sparse.len, 220);
    const sparse_top = TABLE_TOOLBAR_H + sparse_table.rowHeight(nextSourceLine(sparse, 0).line);
    const sparse_offset = md.tableRowDisplayOffsetWithin(sparse, 0, sparse.len, 1);
    try std.testing.expectEqual(sparse_offset + "short".len, tableByteOffsetForPoint(sparse, 0, sparse.len, 220, 0, 0, 219, sparse_top + 6, 0));
}

test "wide table keeps natural column width so it can pan horizontally" {
    const text = "| A | B |\n| --- | --- |\n| short | `C:/very/long/path/that/should/not/wrap/when/the/panel/is/narrow.txt` |\n";
    const table = TableLayout.init(text, 0, text.len, 180);
    try std.testing.expect(table.overflows);
    try std.testing.expect(table.width() > 180);
    try std.testing.expectEqual(table.clipWidth(), @as(f32, 180));
    const header = nextSourceLine(text, 0);
    const body_top = TABLE_TOOLBAR_H + table.rowHeight(header.line);
    const second_cell_x = 1 + table.widths[0] + table.pad * 2 + 1;
    const display = try md.allocDisplayText(std.testing.allocator, text);
    defer std.testing.allocator.free(display);
    const unpanned = tableByteOffsetForPoint(text, 0, text.len, 180, 0, 0, 10, body_top + TABLE_CELL_PAD_Y + 1, 0);
    const panned = tableByteOffsetForPoint(text, 0, text.len, 180, 0, 0, 10, body_top + TABLE_CELL_PAD_Y + 1, second_cell_x);
    try std.testing.expect(panned > unpanned);
    try std.testing.expect(std.mem.startsWith(u8, display[panned..], "C:/") or std.mem.indexOf(u8, display[panned..], "long") != null);
}

test "table line wrapping preserves UTF-8 boundaries and right alignment" {
    var lines = TableCellLines{ .text = "中文😀abc", .width = 30, .alignment = .right };
    var bytes: usize = 0;
    while (lines.next()) |line| {
        try std.testing.expect(std.unicode.utf8ValidateSlice(line.text));
        try std.testing.expectEqual(bytes, line.offset);
        try std.testing.expect(line.inset >= 0);
        bytes += line.text.len;
    }
    try std.testing.expectEqual(@as(usize, "中文😀abc".len), bytes);
}
