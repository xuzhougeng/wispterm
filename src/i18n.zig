//! UI 文案国际化（i18n）核心：扁平字段目录 + 当前语言。
//! 设计见 https://github.com/xuzhougeng/wispterm/blob/v1.49.0/docs/superpowers/specs/2026-06-01-i18n-infrastructure-design.md
const app_io = @import("runtime.zig");
const std = @import("std");
const builtin = @import("builtin");
const command_center_state = @import("command/center_state.zig");
const CommandAction = command_center_state.CommandAction;

pub const Lang = enum { en, zh_CN };

/// 调用点直接替换的扁平文案。字段无默认值 → 任一 locale 漏填某字段编译期报错，
/// 这是「方案 A」comptime 完整性保证的落地（无需手写 assert）。
pub const Strings = struct {
    /// 预留给未来的语言选择 UI；当前仅用于演示 catalog 与测试，生产代码暂未读取。
    language_name: []const u8,
    preview_not_found: []const u8,
    preview_access_denied: []const u8,
    preview_not_text: []const u8,
    toast_wechat_not_connected: []const u8,
    // —— Agent 注意力通知（终端 OSC 7748 边沿 + in-app AI 会话回合边沿）——
    notif_agent_done: []const u8,
    notif_agent_attention: []const u8,
    toast_wechat_poller_started: []const u8,
    toast_wechat_poller_stopped: []const u8,
    toast_wechat_direct_disabled: []const u8,

    // —— 设置页 ——
    settings_title: []const u8,
    settings_font_size: []const u8,
    settings_theme: []const u8,
    settings_cursor_style: []const u8,
    settings_cursor_blink: []const u8,
    settings_focus_follows_mouse: []const u8,
    settings_restore_tabs: []const u8,
    settings_start_menu: []const u8,
    settings_startup: []const u8,
    settings_shell: []const u8,
    settings_default_ai: []const u8,
    settings_weixin_direct: []const u8,
    settings_distill_suggest: []const u8,
    settings_proxy_system: []const u8,
    settings_language: []const u8,
    settings_raw_config: []const u8,
    settings_restore_defaults: []const u8,
    restore_defaults_title: []const u8,
    restore_defaults_body: []const u8,
    restore_defaults_hint: []const u8,
    restore_defaults_apply: []const u8,
    restore_defaults_cancel: []const u8,
    update_pill_label: []const u8,
    update_pill_hint: []const u8,
    update_restart_title_prefix: []const u8,
    update_restart_title_suffix: []const u8,
    update_restart_body: []const u8,
    update_restart_hint: []const u8,
    update_restart_apply: []const u8,
    update_restart_later: []const u8,
    update_restarting: []const u8,
    update_restart_failed: []const u8,
    settings_value_on: []const u8,
    settings_value_off: []const u8,
    settings_value_open: []const u8,
    settings_value_none: []const u8,
    settings_lang_auto: []const u8,
    settings_workbench_footer: []const u8,

    // —— 记忆中心工作台 ——
    memory_center_title: []const u8,
    password_store_title: []const u8,
    sync_title: []const u8,
    memory_center_source: []const u8,
    memory_center_detail: []const u8,
    memory_source_remembered: []const u8,
    memory_source_digest: []const u8,
    memory_empty_title: []const u8,
    memory_empty_action: []const u8,
    memory_detail_empty: []const u8,
    memory_detail_select: []const u8,
    memory_source_settings: []const u8,
    memory_location_local: []const u8,
    memory_location_disabled: []const u8,
    memory_settings_help: []const u8,
    memory_settings_location: []const u8,
    memory_settings_saved: []const u8,
    memory_settings_failed: []const u8,
    memory_footer: []const u8,

    // —— 对话中心工作台 ——
    conversation_center_title: []const u8,
    conversation_center_source: []const u8,
    conversation_center_dates: []const u8,
    conversation_center_detail: []const u8,
    conversation_center_all_dates: []const u8,
    conversation_center_empty: []const u8,
    conversation_center_detail_empty: []const u8,
    conversation_center_detail_select: []const u8,
    conversation_center_footer: []const u8,
    conversation_center_resume: []const u8,
    conversation_center_search_placeholder: []const u8,
    cmd_palette_open_conversation_center: []const u8,

    // —— 会话启动器 & AI 智能体对话框 ——
    sl_new_session: []const u8,
    sl_ai_agent: []const u8,
    sl_sessions: []const u8,
    sl_sessions_detail: []const u8,
    sl_memory_detail: []const u8,
    sl_settings_detail: []const u8,
    sl_skill_center: []const u8,
    pf_title: []const u8,
    pf_detail: []const u8,
    pf_legend: []const u8,
    pf_form_legend: []const u8,
    pf_profile_list: []const u8,

    // —— Skill Center 面板 ——
    sc_local: []const u8,
    sc_wsl: []const u8,
    sc_toast_synced: []const u8,
    sc_toast_sync_failed: []const u8,
    sc_busy_syncing: []const u8,
    sc_toast_op_busy: []const u8,
    sc_toast_sync_failed_prefix: []const u8,
    sc_toast_in_sync: []const u8,
    sc_toast_no_conn: []const u8,
    sc_toast_read_failed: []const u8,
    sc_confirm_suffix: []const u8,

    // —— Skill Center v2 (library + targets) ——
    sc_legend_v2: []const u8,
    sc_legend_import: []const u8,
    sc_busy_loading: []const u8,
    sc_tool_toggle_failed: []const u8,
    sc_tool_enabled: []const u8,
    sc_tool_disabled: []const u8,
    sc_pick_deploy: []const u8,
    sc_pick_import: []const u8,
    sc_import_title: []const u8,
    sc_sw_claude: []const u8,
    sc_sw_codex: []const u8,
    sc_marker_new: []const u8,
    sc_marker_same: []const u8,
    sc_marker_differ: []const u8,
    sc_toast_imported: []const u8,
    sc_url_prompt: []const u8,
    sc_pick_install: []const u8,
    sc_preview_hint: []const u8,
    sc_busy_fetching: []const u8,
    sc_busy_installing: []const u8,
    sc_toast_installed: []const u8,
    sc_toast_install_partial: []const u8,
    sc_toast_no_skills: []const u8,
    sc_toast_bad_url: []const u8,
    sc_toast_truncated: []const u8,

    sl_llm_providers: []const u8,
    sl_new_llm_provider: []const u8,
    sl_edit_llm_provider: []const u8,
    sl_delete_llm_provider: []const u8,
    sl_ssh_server: []const u8,
    sl_ssh_servers: []const u8,
    sl_new_ssh_server: []const u8,
    sl_edit_ssh_server: []const u8,
    sl_delete_ssh_server: []const u8,
    sl_delete_selected_ssh_servers: []const u8,
    sl_search_ssh_servers: []const u8,
    sl_cancel: []const u8,
    sl_save: []const u8,
    sl_back: []const u8,
    sl_save_open: []const u8,
    sl_save_connect: []const u8,
    sl_v_add: []const u8,
    sl_v_choose: []const u8,
    sl_v_no_profile: []const u8,
    sl_v_no_server: []const u8,
    sl_v_manage: []const u8,
    sl_v_profile: []const u8,
    sl_v_agent: []const u8,
    sl_v_connect_server: []const u8,
    // MCP servers panel (mirrors the SSH picker style).
    mcp_servers_title: []const u8,
    mcp_list_hint: []const u8,
    mcp_search: []const u8,
    mcp_new_server: []const u8,
    mcp_edit_json: []const u8,
    mcp_close: []const u8,
    mcp_v_file: []const u8,
    mcp_add_title: []const u8,
    mcp_edit_title: []const u8,
    mcp_form_hint: []const u8,
    mcp_test: []const u8,
    mcp_delete: []const u8,
    sl_hint_main: []const u8,
    sl_hint_ai_form: []const u8,
    sl_hint_ai_manage: []const u8,
    sl_hint_choose_profile_edit: []const u8,
    sl_hint_choose_profile_delete: []const u8,
    sl_hint_ssh_form: []const u8,
    sl_hint_ssh_filter_edits: []const u8,
    sl_hint_ssh_filter_manage: []const u8,
    sl_hint_ssh_filter_choose_edit: []const u8,
    sl_hint_choose_server_edit: []const u8,
    sl_hint_ssh_filter_choose_delete: []const u8,
    sl_hint_choose_server_delete: []const u8,
    sl_ai_profile_name: []const u8,
    sl_ai_base_url: []const u8,
    sl_ai_api_key: []const u8,
    sl_ai_oauth_api_key: []const u8,
    sl_ai_oauth_enter: []const u8,
    sl_ai_oauth_waiting: []const u8,
    sl_ai_oauth_connecting: []const u8,
    sl_ai_oauth_busy: []const u8,
    sl_ai_oauth_signed_in: []const u8,
    sl_ai_oauth_failed: []const u8,
    sl_switch_model_title: []const u8,
    sl_switch_model_hint: []const u8,
    ai_summary_card_title: []const u8,
    // —— AI 对话卡片：ask_user 问题卡 / 工具卡 / 审批卡 ——
    ai_question_hint: []const u8,
    ai_question_hint_numbered: []const u8,
    ai_question_answered: []const u8,
    // —— 安装会改动原有软件时的提问 ——
    ai_install_changes: []const u8,
    ai_install_whole: []const u8,
    ai_install_slow: []const u8,
    ai_install_removed: []const u8,
    ai_install_downgraded: []const u8,
    ai_install_ask: []const u8,
    ai_install_keep: []const u8,
    ai_install_keep_hint: []const u8,
    ai_install_go: []const u8,
    ai_install_go_hint: []const u8,
    // —— 装完后默认启动的程序变了时的提问 ——
    ai_default_changed: []const u8,
    ai_default_before: []const u8,
    ai_default_now: []const u8,
    ai_default_nothing: []const u8,
    ai_default_ask: []const u8,
    ai_default_back: []const u8,
    ai_default_back_hint: []const u8,
    ai_default_new: []const u8,
    ai_default_new_hint: []const u8,
    // —— AI 没能正常结束时的说明 ——
    ai_end_empty: []const u8,
    ai_end_garbled: []const u8,
    ai_end_too_long: []const u8,
    ai_end_unchecked: []const u8,
    ai_tool_call: []const u8,
    ai_tool_result: []const u8,
    ai_tool_update: []const u8,
    /// 追加在步骤数之后："3" + " steps"。
    ai_steps_suffix: []const u8,
    ai_thinking_title: []const u8,
    /// 审批卡标题 = prefix + 工具名 + suffix。
    ai_approve_prefix: []const u8,
    ai_approve_suffix: []const u8,
    ai_approve_hint: []const u8,
    ai_model_no_profiles: []const u8,
    ai_model_unknown_profile: []const u8,
    sl_ai_model: []const u8,
    sl_ai_system: []const u8,
    sl_ai_thinking: []const u8,
    sl_ai_effort: []const u8,
    sl_ai_stream: []const u8,
    sl_ai_agent_field: []const u8,
    sl_ai_protocol: []const u8,
    sl_ai_max_tokens: []const u8,
    sl_magpie_context: []const u8,
    sl_hint_magpie_form: []const u8,
    sl_ai_vision: []const u8,
    sl_ai_command: []const u8,
    sl_ssh_server_name: []const u8,
    sl_ssh_ip_host: []const u8,
    sl_ssh_user: []const u8,
    sl_ssh_password: []const u8,
    sl_ssh_port: []const u8,
    sl_ssh_jump_host: []const u8,
    sl_ssh_proxy_type: []const u8,
    sl_ssh_proxy_host: []const u8,
    sl_ssh_proxy_port: []const u8,
    sl_ssh_proxy_none: []const u8,
    sl_ssh_proxy_invalid: []const u8,
    sl_ssh_proxy_jump_conflict: []const u8,
    sl_ssh_auth_method: []const u8,
    sl_ssh_identity_file: []const u8,
    sl_mode_chat: []const u8,
    sl_default_suffix: []const u8,

    // —— 命令面板 chrome ——
    cmd_palette_filter_placeholder: []const u8,
    cmd_palette_no_sessions: []const u8,
    session_groups: [4][]const u8,
    session_states: [8][]const u8,
    sessions_search: []const u8,
    sessions_hint: []const u8,
    sessions_empty: []const u8,
    sessions_no_match: []const u8,
    sessions_gone: []const u8,
    undo_empty: []const u8,
    undo_failed: []const u8,
    cmd_palette_sidebar_tag: []const u8,
    cmd_palette_group_today: []const u8,
    cmd_palette_group_yesterday: []const u8,
    cmd_palette_group_past_week: []const u8,
    cmd_palette_group_earlier: []const u8,
    cmd_palette_source_all: []const u8,
    cmd_palette_source_sidebar: []const u8,
    cmd_palette_source_tab: []const u8,
    cmd_palette_history_search_placeholder: []const u8,
    copilot_picker_title: []const u8,
    copilot_picker_new: []const u8,

    // —— 状态 Toast ——
    toast_enable_weixin_first: []const u8,
    toast_wechat_login_failed: []const u8,
    toast_wechat_poller_already_running: []const u8,
    toast_wechat_start_failed: []const u8,
    toast_wechat_binding_saved_stopped: []const u8,
    toast_wechat_not_active: []const u8,
    toast_wechat_login_waiting: []const u8,
    toast_wechat_poller_already_stopped: []const u8,
    toast_wechat_unbind_failed: []const u8,
    toast_wechat_unbound: []const u8,
    toast_copied_prefix: []const u8,
    toast_copied_bytes_suffix: []const u8,

    // —— 传输 Toast 动词 ——
    tt_downloading: []const u8,
    tt_downloaded: []const u8,
    tt_download_failed: []const u8,
    tt_download_interrupted: []const u8,
    tt_download: []const u8,
    tt_uploading: []const u8,
    tt_uploaded: []const u8,
    tt_upload_failed: []const u8,
    tt_upload_interrupted: []const u8,
    tt_upload: []const u8,

    // —— 键盘快捷键浮层 ——
    shortcuts_heading: []const u8,
    shortcuts_hint: []const u8,
    shortcuts_unbound: []const u8,

    // —— 快速配置 AI ——
    quick_ai_form_title: []const u8,
    quick_ai_register_row: []const u8,
    quick_ai_tutorial_row: []const u8,
    quick_ai_verify_row: []const u8,
    quick_ai_status_idle: []const u8,
    quick_ai_status_verifying: []const u8,
    quick_ai_status_empty: []const u8,
    quick_ai_status_invalid: []const u8,
    quick_ai_status_network: []const u8,
    quick_ai_status_full: []const u8,
    toast_quick_ai_done: []const u8,

    // —— 飞书凭证表单 ——
    feishu_form_title: []const u8,
    feishu_form_enabled: []const u8,
    feishu_form_international: []const u8,
    feishu_form_app_id: []const u8,
    feishu_form_app_secret: []const u8,
    feishu_form_secret_set_hint: []const u8,
    feishu_form_save: []const u8,
    feishu_form_scan: []const u8,
    feishu_form_scan_hint: []const u8,
    toast_feishu_restart: []const u8,
    toast_feishu_scan_failed: []const u8,
    toast_feishu_scan_success: []const u8,

    // —— 工作区 Recipe（命名布局）——
    recipe_form_title: []const u8,
    recipe_form_hint: []const u8,
    recipe_name_label: []const u8,
    recipe_save_row: []const u8,
    toast_recipe_save_failed: []const u8,
    toast_recipe_invalid_name: []const u8,
    toast_recipe_name_taken: []const u8,
    toast_recipe_import_failed: []const u8,
    toast_recipe_restore_failed: []const u8,
    toast_recipe_ai_failed: []const u8,
    toast_recipe_open_hint: []const u8,
    toast_password_copied: []const u8,
    toast_sync_started: []const u8,
    toast_sync_setup_first: []const u8,
    toast_ssh_latency_requires_ssh: []const u8,
    toast_ssh_latency_jump_unsupported: []const u8,
    toast_paste_image_empty: []const u8,
    toast_paste_image_pasted_text: []const u8,
    toast_paste_image_failed: []const u8,
    toast_paste_image_too_large: []const u8,
    toast_paste_image_no_vision: []const u8,
    ssh_latency_on: []const u8,
    ssh_latency_off: []const u8,
};

const en = Strings{
    .language_name = "English",
    .preview_not_found = "File not found",
    .preview_access_denied = "Access denied",
    .preview_not_text = "Not a UTF-8 text file",
    .toast_wechat_not_connected = "WeChat not connected",
    .notif_agent_done = "Finished — your turn",
    .notif_agent_attention = "Waiting for your approval",
    .toast_wechat_poller_started = "WeChat poller started",
    .toast_wechat_poller_stopped = "WeChat poller stopped",
    .toast_wechat_direct_disabled = "WeChat direct disabled",

    .settings_title = "Settings",
    .settings_font_size = "Font size",
    .settings_theme = "Theme",
    .settings_cursor_style = "Cursor style",
    .settings_cursor_blink = "Cursor blink",
    .settings_focus_follows_mouse = "Focus follows mouse",
    .settings_restore_tabs = "Restore tabs on startup",
    .settings_start_menu = "Windows Start menu",
    .settings_startup = "Start when signing in",
    .settings_shell = "Shell for new tabs",
    .settings_default_ai = "Default AI",
    .settings_weixin_direct = "WeChat direct",
    .settings_distill_suggest = "Distill skill suggestions",
    .settings_proxy_system = "System proxy",
    .settings_language = "Language",
    .settings_raw_config = "Raw config file",
    .settings_restore_defaults = "Restore default settings",
    .restore_defaults_title = "Restore default settings?",
    .restore_defaults_body = "Settings on this page revert to defaults. AI profiles, keybinds, and other config are kept.",
    .restore_defaults_hint = "Press Esc or Cancel to keep your settings.",
    .restore_defaults_apply = "Restore",
    .restore_defaults_cancel = "Cancel",
    .update_pill_label = "Update",
    .update_pill_hint = "A new version is downloaded and verified. Click to restart into it.",
    .update_restart_title_prefix = "Restart to update to ",
    .update_restart_title_suffix = "?",
    .update_restart_body = "Restarting closes every open tab and the programs running in it.",
    .update_restart_hint = "Choose Later to install it when you next quit WispTerm.",
    .update_restart_apply = "Restart",
    .update_restart_later = "Later",
    .update_restarting = "Restarting into the new version...",
    .update_restart_failed = "The new version did not start, so WispTerm kept this version.",
    .settings_value_on = "on",
    .settings_value_off = "off",
    .settings_value_open = "open",
    .settings_value_none = "(none)",
    .settings_lang_auto = "Auto",
    .settings_workbench_footer = "Changes save automatically   Up/Down: navigate   Left/Right: adjust",

    .memory_center_title = "Memory Center",
    .password_store_title = "Password Store",
    .sync_title = "Sync",
    .memory_center_source = "SOURCE",
    .memory_center_detail = "Memory Detail",
    .memory_source_remembered = "AI Remembered",
    .memory_source_digest = "Memory Digest",
    .memory_empty_title = "No memories yet",
    .memory_empty_action = "Run Memory Digest",
    .memory_detail_empty = "No memory selected.",
    .memory_detail_select = "Select a memory row to inspect it.",
    .memory_source_settings = "Source settings",
    .memory_location_local = "Local computer",
    .memory_location_disabled = "Location disabled",
    .memory_settings_help = "Each location has its own tools. Toggle the location to enable or pause collection; its tool choices are retained. Changes are saved immediately for the next digest. Existing summaries are kept.",
    .memory_settings_location = "Collection location",
    .memory_settings_saved = "Source settings saved",
    .memory_settings_failed = "Could not save source settings",
    .memory_footer = "Tab / Left / Right: source   Up / Down: select   Space: toggle   D: run digest",

    .conversation_center_title = "Conversation Center",
    .conversation_center_source = "SOURCE",
    .conversation_center_dates = "DATE",
    .conversation_center_detail = "Preview",
    .conversation_center_all_dates = "All dates",
    .conversation_center_empty = "No conversations match these filters.",
    .conversation_center_detail_empty = "No conversation selected.",
    .conversation_center_detail_select = "Select a conversation to preview it.",
    .conversation_center_footer = "Enter: resume   Del: delete   Left/Right: filters/list/preview   Type: search",
    .conversation_center_resume = "Resume",
    .conversation_center_search_placeholder = "Search conversations",
    .cmd_palette_open_conversation_center = "Open Center",

    .sl_new_session = "New Session",
    .sl_ai_agent = "Copilot",
    .sl_sessions = "Sessions",
    .sl_sessions_detail = "Browse Codex / Claude Code sessions",
    .sl_memory_detail = "Facts and digests",
    .sl_settings_detail = "Interface and config",
    .sl_skill_center = "Skill Center",
    .pf_title = "Port Forwarding",
    .pf_detail = "Manage SSH port forwarding rules",
    .pf_legend = "[n] new   [e] edit   [space] start/stop   [r] restart   [a] auto   [d] delete   [esc] close/cancel",
    .pf_form_legend = "[up/down] move   [left/right/space] change   [enter] save   [esc] cancel",
    .pf_profile_list = "SSH profiles",

    .sc_local = "Local",
    .sc_wsl = "WSL",
    .sc_toast_synced = "Skill synced",
    .sc_toast_sync_failed = "Skill sync failed",
    .sc_busy_syncing = "Syncing…",
    .sc_toast_op_busy = "A sync is already running",
    .sc_toast_sync_failed_prefix = "Sync failed: ",
    .sc_toast_in_sync = "Already in sync",
    .sc_toast_no_conn = "Can't connect to the selected server",
    .sc_toast_read_failed = "Couldn't read SKILL.md",
    .sc_confirm_suffix = "— content differs. [⏎] confirm  [esc] cancel",

    .sc_legend_v2 = "[space] preview   [↵] deploy   [i] import   [t] import tool   [e] toggle   [g] get   [r] rescan",
    .sc_legend_import = "[space] preview   [↵] import   [esc] back",
    .sc_busy_loading = "Loading…",
    .sc_tool_toggle_failed = "Tool enable state could not be updated",
    .sc_tool_enabled = "Tool enabled",
    .sc_tool_disabled = "Tool disabled",
    .sc_pick_deploy = "Deploy to…  (↑/↓ + ⏎, esc to cancel)",
    .sc_pick_import = "Import from…  (↑/↓ + ⏎, esc to cancel)",
    .sc_import_title = "Pick a skill to import  (↑/↓ + ⏎, esc to cancel)",
    .sc_sw_claude = "Claude Code",
    .sc_sw_codex = "Codex",
    .sc_marker_new = "new",
    .sc_marker_same = "same",
    .sc_marker_differ = "differs",
    .sc_toast_imported = "Skill imported",
    .sc_url_prompt = "Paste a GitHub skills URL, then ↵   (esc to cancel)",
    .sc_pick_install = "Select skills to install   ([space] toggle  [a] all  [↵] install  esc cancel)",
    .sc_preview_hint = "esc/space close   ↑/↓ PgUp/PgDn scroll",
    .sc_busy_fetching = "Fetching…",
    .sc_busy_installing = "Installing…",
    .sc_toast_installed = "Skills installed",
    .sc_toast_install_partial = "Some skills failed to install",
    .sc_toast_no_skills = "No skills found at that URL",
    .sc_toast_bad_url = "Couldn't parse that GitHub URL",
    .sc_toast_truncated = "Repo is large — the skill list may be incomplete",

    .sl_llm_providers = "LLM Providers",
    .sl_new_llm_provider = "New LLM Provider",
    .sl_edit_llm_provider = "Edit LLM Provider",
    .sl_delete_llm_provider = "Delete LLM Provider",
    .sl_ssh_server = "SSH Server",
    .sl_ssh_servers = "SSH Servers",
    .sl_new_ssh_server = "New SSH Server",
    .sl_edit_ssh_server = "Edit SSH Server",
    .sl_delete_ssh_server = "Delete SSH Server",
    .sl_delete_selected_ssh_servers = "Delete Selected",
    .sl_search_ssh_servers = "Search SSH servers",
    .mcp_servers_title = "MCP Servers",
    .mcp_list_hint = "Type to filter \u{00b7} Enter edits \u{00b7} Space enable/disable",
    .mcp_search = "Search MCP servers",
    .mcp_new_server = "New MCP Server",
    .mcp_edit_json = "Edit mcp.json",
    .mcp_close = "Close",
    .mcp_v_file = "file",
    .mcp_add_title = "Add MCP Server",
    .mcp_edit_title = "Edit MCP Server",
    .mcp_form_hint = "Enter saves \u{00b7} Tab/\u{2191}\u{2193} move \u{00b7} Esc back",
    .mcp_test = "Test connection",
    .mcp_delete = "Delete",
    .sl_cancel = "Cancel",
    .sl_save = "Save",
    .sl_back = "Back",
    .sl_save_open = "Save & Open",
    .sl_save_connect = "Save & Connect",
    .sl_v_add = "add",
    .sl_v_choose = "choose",
    .sl_v_no_profile = "no profile",
    .sl_v_no_server = "no server",
    .sl_v_manage = "manage",
    .sl_v_profile = "profile",
    .sl_v_agent = "agent",
    .sl_v_connect_server = "connect server",
    .sl_hint_main = "Up/Down select, Enter starts",
    .sl_hint_ai_form = "Configure once, then Enter opens",
    .sl_hint_ai_manage = "Enter opens, New/Edit/Delete manage",
    .sl_hint_choose_profile_edit = "Choose a profile to edit",
    .sl_hint_choose_profile_delete = "Choose a profile to delete",
    .sl_hint_ssh_form = "Tab changes field, Enter connects",
    .sl_hint_ssh_filter_edits = "Type to filter, Backspace edits, Enter connects",
    .sl_hint_ssh_filter_manage = "Type to filter, Enter connects, New/Edit/Delete manage",
    .sl_hint_ssh_filter_choose_edit = "Type to filter, Choose a server to edit",
    .sl_hint_choose_server_edit = "Choose a server to edit",
    .sl_hint_ssh_filter_choose_delete = "Type to filter, Space selects, Enter deletes selected",
    .sl_hint_choose_server_delete = "Space selects, Enter deletes selected",
    .sl_ai_profile_name = "Profile name",
    .sl_ai_base_url = "Base URL",
    .sl_ai_api_key = "API key",
    .sl_ai_oauth_api_key = "optional",
    .sl_ai_oauth_enter = "Enter to sign in",
    .sl_ai_oauth_waiting = "approve in the browser",
    .sl_ai_oauth_connecting = "Connecting…",
    .sl_ai_oauth_busy = "Sign-in already running",
    .sl_ai_oauth_signed_in = "Signed in",
    .sl_ai_oauth_failed = "Sign-in failed — Enter retries",
    .sl_switch_model_title = "Switch Model",
    .sl_switch_model_hint = "Choose a profile, or Esc to cancel",
    .ai_summary_card_title = "Conversation summary",
    .ai_question_hint = "Click an option, or type your answer below",
    .ai_question_hint_numbered = "Click an option, or type its number or your answer below",
    .ai_question_answered = "Answered",
    .ai_install_changes = "This command would change software you already have:",
    .ai_install_whole = "This command would remove or replace a whole environment you already have:",
    .ai_install_slow = "WispTerm could not work out in time whether this command changes software you already have.",
    .ai_install_removed = "removed",
    .ai_install_downgraded = "downgrade",
    .ai_install_ask = "Run it anyway?",
    .ai_install_keep = "No, keep what I have (recommended)",
    .ai_install_keep_hint = "The AI looks for another way, such as a separate new environment",
    .ai_install_go = "Run it anyway",
    .ai_install_go_hint = "The software listed above will be changed",
    .ai_default_changed = "After this work, these names start a different program in a new terminal:",
    .ai_default_before = "before:",
    .ai_default_now = "now:",
    .ai_default_nothing = "not found",
    .ai_default_ask = "Keep this change?",
    .ai_default_back = "No, start what I had before (recommended)",
    .ai_default_back_hint = "The new software stays installed; the AI tells you another way to start it",
    .ai_default_new = "Yes, use the new ones",
    .ai_default_new_hint = "What you had needs its full path from now on",
    .ai_end_empty = "the model ended without an answer, also when asked again. The steps above show what it did. Send a message to continue.",
    .ai_end_unchecked = "the terminal was busy, so the software you already had could not be compared with how it was before. WispTerm tries again before the next reply.",
    .ai_end_garbled = "the text above is not readable, also when the model was asked again. The steps above show what it did. Send a message to continue.",
    .ai_end_too_long = "this conversation is longer than the model can read at once, also after WispTerm shortened older output, so the work stopped here. The steps above show what was already done. To go on, start a new conversation and say what is left, or switch to a model with a larger context.",
    .ai_tool_call = "Tool call",
    .ai_tool_result = "Tool result",
    .ai_tool_update = "Tool update",
    .ai_steps_suffix = " steps",
    .ai_thinking_title = "Thinking",
    .ai_approve_prefix = "Approve ",
    .ai_approve_suffix = "?",
    .ai_approve_hint = "Enter/Y to run, Esc/N to deny",
    .ai_model_no_profiles = "No AI profiles configured. Add one in Settings → AI profiles.",
    .ai_model_unknown_profile = "No AI profile by that name; choose one from the list.",
    .sl_ai_model = "Model",
    .sl_ai_system = "System",
    .sl_ai_thinking = "Thinking",
    .sl_ai_effort = "Effort",
    .sl_ai_stream = "Stream",
    .sl_ai_agent_field = "Agent",
    .sl_ai_protocol = "Protocol",
    .sl_ai_max_tokens = "Max Output Tokens",
    .sl_magpie_context = "Magpie · Context:",
    .sl_hint_magpie_form = "Magpie · Context unknown · Options in magpie.json",
    .sl_ai_vision = "Vision",
    .sl_ai_command = "Sign in",
    .sl_ssh_server_name = "Server name",
    .sl_ssh_ip_host = "IP / host",
    .sl_ssh_user = "User",
    .sl_ssh_password = "Password",
    .sl_ssh_port = "Port",
    .sl_ssh_jump_host = "Jump host",
    .sl_ssh_proxy_type = "Network proxy",
    .sl_ssh_proxy_host = "Proxy host",
    .sl_ssh_proxy_port = "Proxy port",
    .sl_ssh_proxy_none = "No proxy",
    .sl_ssh_proxy_invalid = "Invalid proxy: choose SOCKS5/HTTP, a host without a URL scheme, and port 1-65535",
    .sl_ssh_proxy_jump_conflict = "Network proxy and SSH jump host cannot be combined yet; choose one route",
    .sl_ssh_auth_method = "Auth method",
    .sl_ssh_identity_file = "Identity file",
    .sl_mode_chat = "Chat",
    .sl_default_suffix = " (default)",

    .cmd_palette_filter_placeholder = "Execute a command or pick a theme…",
    .cmd_palette_no_sessions = "No saved Copilot sessions",
    .session_groups = .{ "WAITING FOR YOU", "WORKING", "DONE", "IDLE" },
    .session_states = .{ "Idle", "Idle", "Working", "Needs approval", "Needs input", "Stopped", "Failed", "Done" },
    .sessions_search = "Search agent sessions…",
    .sessions_hint = "↑↓ Select   Enter Jump   Esc Close",
    .sessions_empty = "No active agents. Start an agent in a terminal.",
    .sessions_no_match = "No matching sessions",
    .sessions_gone = "This session is no longer open",
    .undo_empty = "No closed tabs or splits to reopen",
    .undo_failed = "Could not reopen the tab or split",
    .cmd_palette_sidebar_tag = "Sidebar",
    .cmd_palette_group_today = "Today",
    .cmd_palette_group_yesterday = "Yesterday",
    .cmd_palette_group_past_week = "Past 7 days",
    .cmd_palette_group_earlier = "Earlier",
    .cmd_palette_source_all = "All",
    .cmd_palette_source_sidebar = "Sidebar",
    .cmd_palette_source_tab = "Tab",
    .cmd_palette_history_search_placeholder = "Search Copilot history",
    .copilot_picker_title = "Copilot conversations (Up/Down, Enter, Delete, Esc)",
    .copilot_picker_new = "+ New conversation",

    .toast_enable_weixin_first = "Enable weixin-direct-enabled first, then restart WispTerm",
    .toast_wechat_login_failed = "WeChat login failed to start",
    .toast_wechat_poller_already_running = "WeChat poller already running",
    .toast_wechat_start_failed = "WeChat start failed",
    .toast_wechat_binding_saved_stopped = "WeChat binding saved; poller stopped",
    .toast_wechat_not_active = "WeChat direct is not active",
    .toast_wechat_login_waiting = "WeChat login is still waiting",
    .toast_wechat_poller_already_stopped = "WeChat poller already stopped",
    .toast_wechat_unbind_failed = "WeChat unbind failed",
    .toast_wechat_unbound = "WeChat unbound",
    .toast_copied_prefix = "Copied (",
    .toast_copied_bytes_suffix = " bytes)",

    .tt_downloading = "Downloading",
    .tt_downloaded = "Downloaded",
    .tt_download_failed = "Download failed",
    .tt_download_interrupted = "Download interrupted",
    .tt_download = "Download",
    .tt_uploading = "Uploading",
    .tt_uploaded = "Uploaded",
    .tt_upload_failed = "Upload failed",
    .tt_upload_interrupted = "Upload interrupted",
    .tt_upload = "Upload",

    .shortcuts_heading = "Keyboard shortcuts",
    .shortcuts_hint = "Press any key or click to hide",
    .shortcuts_unbound = "unbound",

    .quick_ai_form_title = "Quick Configure AI",
    .quick_ai_register_row = "1. Register at platform.deepseek.com  (Enter to open)",
    .quick_ai_tutorial_row = "2. Open the setup guide  (Enter to open)",
    .quick_ai_verify_row = "Verify & Save",
    .quick_ai_status_idle = "Paste your API key, then Verify.",
    .quick_ai_status_verifying = "Verifying…",
    .quick_ai_status_empty = "Paste an API key first.",
    .quick_ai_status_invalid = "Invalid API key — check it and retry.",
    .quick_ai_status_network = "Network error — check your connection and retry.",
    .quick_ai_status_full = "Too many AI profiles — remove one and retry.",
    .toast_quick_ai_done = "AI configured — DeepSeek is ready.",

    .feishu_form_title = "Feishu bot config",
    .feishu_form_enabled = "Enabled",
    .feishu_form_international = "International (Lark)",
    .feishu_form_app_id = "App ID",
    .feishu_form_app_secret = "App Secret",
    .feishu_form_secret_set_hint = "already set — leave blank to keep",
    .feishu_form_save = "Save",
    .feishu_form_scan = "Create app via QR",
    .feishu_form_scan_hint = "Scan with Feishu to auto-fill app_id/secret",
    .toast_feishu_restart = "Feishu setting updated — restart WispTerm to apply",
    .toast_feishu_scan_failed = "App creation failed, please retry",
    .toast_feishu_scan_success = "App created, credentials filled in — please save",

    .recipe_form_title = "Save Workspace Recipe",
    .recipe_form_hint = "Type a name, Enter to save",
    .recipe_name_label = "Name:",
    .recipe_save_row = "Save Recipe",
    .toast_recipe_save_failed = "Could not save recipe",
    .toast_recipe_invalid_name = "Invalid recipe name",
    .toast_recipe_name_taken = "A recipe with that name already exists",
    .toast_recipe_import_failed = "Could not import recipe (invalid file)",
    .toast_recipe_restore_failed = "Recipe could not be restored",
    .toast_recipe_ai_failed = "Some AI tabs could not be restored",
    .toast_recipe_open_hint = "Type a recipe name in the Command Palette and press Enter",
    .toast_password_copied = "Password copied: ",
    .toast_sync_started = "Syncing with your drive…",
    .toast_sync_setup_first = "Set up sync first: enter the drive and the sync passphrase",
    .toast_ssh_latency_requires_ssh = "Open a WispTerm SSH session first",
    .toast_ssh_latency_jump_unsupported = "Ping cannot measure an SSH route through a jump host or network proxy",
    .toast_paste_image_empty = "Clipboard has no image or text",
    .toast_paste_image_pasted_text = "No image on the clipboard — pasted text instead",
    .toast_paste_image_failed = "Could not read the clipboard image",
    .toast_paste_image_too_large = "Image too large — ignored",
    .toast_paste_image_no_vision = "Vision off for this model — image ignored",
    .ssh_latency_on = "On",
    .ssh_latency_off = "Off",
};

const zh_CN = Strings{
    .language_name = "中文",
    .preview_not_found = "找不到文件",
    .preview_access_denied = "没有权限读取文件",
    .preview_not_text = "文件不是 UTF-8 文本",
    .toast_wechat_not_connected = "微信未连接",
    .notif_agent_done = "任务完成，轮到你了",
    .notif_agent_attention = "等待你的批准",
    .toast_wechat_poller_started = "微信轮询已启动",
    .toast_wechat_poller_stopped = "微信轮询已停止",
    .toast_wechat_direct_disabled = "微信直连已禁用",

    .settings_title = "设置",
    .settings_font_size = "字号",
    .settings_theme = "主题",
    .settings_cursor_style = "光标样式",
    .settings_cursor_blink = "光标闪烁",
    .settings_focus_follows_mouse = "焦点跟随鼠标",
    .settings_restore_tabs = "启动时恢复标签页",
    .settings_start_menu = "Windows 开始菜单",
    .settings_startup = "开机启动",
    .settings_shell = "新标签页 Shell",
    .settings_default_ai = "默认 AI",
    .settings_weixin_direct = "微信直连",
    .settings_distill_suggest = "技能沉淀建议",
    .settings_proxy_system = "系统代理",
    .settings_language = "语言",
    .settings_raw_config = "原始配置文件",
    .settings_restore_defaults = "恢复默认设置",
    .restore_defaults_title = "恢复默认设置？",
    .restore_defaults_body = "本页设置将恢复为默认值。AI 配置、快捷键等其他配置会保留。",
    .restore_defaults_hint = "按 Esc 或取消以保留当前设置。",
    .restore_defaults_apply = "恢复默认",
    .restore_defaults_cancel = "取消",
    .update_pill_label = "更新",
    .update_pill_hint = "新版本已下载并通过校验，点击重启即可更新。",
    .update_restart_title_prefix = "重启并更新到 ",
    .update_restart_title_suffix = "？",
    .update_restart_body = "重启会关闭所有标签页，以及其中正在运行的程序。",
    .update_restart_hint = "选择“稍后”，会在你下次退出 WispTerm 时自动安装。",
    .update_restart_apply = "重启",
    .update_restart_later = "稍后",
    .update_restarting = "正在重启到新版本…",
    .update_restart_failed = "新版本未能启动，WispTerm 已保留当前版本。",
    .settings_value_on = "开",
    .settings_value_off = "关",
    .settings_value_open = "打开",
    .settings_value_none = "（无）",
    .settings_lang_auto = "自动",
    .settings_workbench_footer = "配置自动保存   ↑↓：浏览   ←→：调整",

    .memory_center_title = "记忆中心",
    .password_store_title = "密码库",
    .sync_title = "同步",
    .memory_center_source = "来源",
    .memory_center_detail = "记忆详情",
    .memory_source_remembered = "AI 记忆",
    .memory_source_digest = "记忆摘要",
    .memory_empty_title = "暂无记忆",
    .memory_empty_action = "运行记忆摘要",
    .memory_detail_empty = "尚未选中记忆。",
    .memory_detail_select = "选择一条记忆以查看详情。",
    .memory_source_settings = "来源配置",
    .memory_location_local = "本机",
    .memory_location_disabled = "此位置已停用",
    .memory_settings_help = "每个位置独立选择下级工具。勾选位置以启用采集，停用位置时保留其工具选择。修改立即保存，下次生成摘要时生效，已有摘要保留。",
    .memory_settings_location = "采集位置",
    .memory_settings_saved = "来源配置已保存",
    .memory_settings_failed = "保存来源配置失败",
    .memory_footer = "Tab / 左 / 右：切换来源   上 / 下：选择   空格：勾选   D：运行摘要",

    .conversation_center_title = "对话中心",
    .conversation_center_source = "来源",
    .conversation_center_dates = "日期",
    .conversation_center_detail = "预览",
    .conversation_center_all_dates = "全部日期",
    .conversation_center_empty = "没有符合筛选条件的对话。",
    .conversation_center_detail_empty = "尚未选中对话。",
    .conversation_center_detail_select = "选择一条对话以预览内容。",
    .conversation_center_footer = "Enter：继续对话   Del：删除   ←→：筛选/列表/预览   输入：搜索",
    .conversation_center_resume = "继续",
    .conversation_center_search_placeholder = "搜索对话",
    .cmd_palette_open_conversation_center = "对话中心",

    .sl_new_session = "新建会话",
    .sl_ai_agent = "副驾",
    .sl_sessions = "会话",
    .sl_sessions_detail = "浏览 Codex / Claude Code 会话",
    .sl_memory_detail = "事实与摘要",
    .sl_settings_detail = "界面与配置",
    .sl_skill_center = "技能中心",
    .pf_title = "端口转发",
    .pf_detail = "管理 SSH 端口转发规则",
    .pf_legend = "[n] 新建   [e] 编辑   [space] 启停   [r] 重启   [a] 自动启动   [d] 删除   [esc] 关闭/取消",
    .pf_form_legend = "[上/下] 切换字段   [左/右 或 空格] 切换选项   [enter] 保存   [esc] 取消",
    .pf_profile_list = "SSH 配置",

    .sc_local = "本地",
    .sc_wsl = "WSL",
    .sc_toast_synced = "技能已同步",
    .sc_toast_sync_failed = "技能同步失败",
    .sc_busy_syncing = "同步中…",
    .sc_toast_op_busy = "同步进行中",
    .sc_toast_sync_failed_prefix = "同步失败: ",
    .sc_toast_in_sync = "已一致，无需同步",
    .sc_toast_no_conn = "无法连接所选服务器",
    .sc_toast_read_failed = "无法读取 SKILL.md",
    .sc_confirm_suffix = "（内容不同）。 [⏎] 确认  [esc] 取消",

    .sc_legend_v2 = "[space] 预览   [↵] 部署   [i] 导入   [t] 导入工具   [e] 开关   [g] 获取   [r] 重新扫描",
    .sc_legend_import = "[space] 预览   [↵] 导入   [esc] 返回",
    .sc_busy_loading = "加载中…",
    .sc_tool_toggle_failed = "无法更新工具启用状态",
    .sc_tool_enabled = "工具已启用",
    .sc_tool_disabled = "工具已禁用",
    .sc_pick_deploy = "部署到…  (↑/↓ + ⏎，esc 取消)",
    .sc_pick_import = "从哪里导入…  (↑/↓ + ⏎，esc 取消)",
    .sc_import_title = "选择要导入的技能  (↑/↓ + ⏎，esc 取消)",
    .sc_sw_claude = "Claude Code",
    .sc_sw_codex = "Codex",
    .sc_marker_new = "新增",
    .sc_marker_same = "一致",
    .sc_marker_differ = "不同",
    .sc_toast_imported = "技能已导入",
    .sc_url_prompt = "粘贴 GitHub 技能链接，然后按 ↵   (esc 取消)",
    .sc_pick_install = "选择要安装的技能   ([space] 选择  [a] 全选  [↵] 安装  esc 取消)",
    .sc_preview_hint = "esc/space 关闭   ↑/↓ PgUp/PgDn 滚动",
    .sc_busy_fetching = "获取中…",
    .sc_busy_installing = "安装中…",
    .sc_toast_installed = "技能已安装",
    .sc_toast_install_partial = "部分技能安装失败",
    .sc_toast_no_skills = "该链接下未找到技能",
    .sc_toast_bad_url = "无法解析该 GitHub 链接",
    .sc_toast_truncated = "仓库较大 —— 技能列表可能不完整",

    .sl_llm_providers = "LLM 提供方",
    .sl_new_llm_provider = "新建 LLM 提供方",
    .sl_edit_llm_provider = "编辑 LLM 提供方",
    .sl_delete_llm_provider = "删除 LLM 提供方",
    .sl_ssh_server = "SSH 服务器",
    .sl_ssh_servers = "SSH 服务器",
    .sl_new_ssh_server = "新建 SSH 服务器",
    .sl_edit_ssh_server = "编辑 SSH 服务器",
    .sl_delete_ssh_server = "删除 SSH 服务器",
    .sl_delete_selected_ssh_servers = "删除选中服务器",
    .sl_search_ssh_servers = "搜索 SSH 服务器",
    .mcp_servers_title = "MCP 服务器",
    .mcp_list_hint = "输入可筛选 \u{00b7} 回车编辑 \u{00b7} 空格启用/禁用",
    .mcp_search = "搜索 MCP 服务器",
    .mcp_new_server = "新建 MCP 服务器",
    .mcp_edit_json = "编辑 mcp.json",
    .mcp_close = "关闭",
    .mcp_v_file = "文件",
    .mcp_add_title = "新建 MCP 服务器",
    .mcp_edit_title = "编辑 MCP 服务器",
    .mcp_form_hint = "回车保存 \u{00b7} Tab/\u{2191}\u{2193} 切换 \u{00b7} Esc 返回",
    .mcp_test = "测试连接",
    .mcp_delete = "删除",
    .sl_cancel = "取消",
    .sl_save = "保存",
    .sl_back = "返回",
    .sl_save_open = "保存并打开",
    .sl_save_connect = "保存并连接",
    .sl_v_add = "新建",
    .sl_v_choose = "选择",
    .sl_v_no_profile = "无配置",
    .sl_v_no_server = "无服务器",
    .sl_v_manage = "管理",
    .sl_v_profile = "配置",
    .sl_v_agent = "智能体",
    .sl_v_connect_server = "连接服务器",
    .sl_hint_main = "上下选择，回车启动",
    .sl_hint_ai_form = "配置一次，回车即打开",
    .sl_hint_ai_manage = "回车打开，新建/编辑/删除可管理",
    .sl_hint_choose_profile_edit = "选择要编辑的配置",
    .sl_hint_choose_profile_delete = "选择要删除的配置",
    .sl_hint_ssh_form = "Tab 切换字段，回车连接",
    .sl_hint_ssh_filter_edits = "输入可筛选，Backspace 编辑，回车连接",
    .sl_hint_ssh_filter_manage = "输入可筛选，回车连接，新建/编辑/删除可管理",
    .sl_hint_ssh_filter_choose_edit = "输入可筛选，选择要编辑的服务器",
    .sl_hint_choose_server_edit = "选择要编辑的服务器",
    .sl_hint_ssh_filter_choose_delete = "输入可筛选，Space 选择，回车删除选中项",
    .sl_hint_choose_server_delete = "Space 选择，回车删除选中项",
    .sl_ai_profile_name = "配置名称",
    .sl_ai_base_url = "接口地址",
    .sl_ai_api_key = "API 密钥",
    .sl_ai_oauth_api_key = "可选",
    .sl_ai_oauth_enter = "回车登录",
    .sl_ai_oauth_waiting = "在浏览器中确认",
    .sl_ai_oauth_connecting = "正在连接…",
    .sl_ai_oauth_busy = "登录进行中",
    .sl_ai_oauth_signed_in = "已登录",
    .sl_ai_oauth_failed = "登录失败，回车重试",
    .sl_switch_model_title = "切换模型",
    .sl_switch_model_hint = "选择一个配置，或按 Esc 取消",
    .ai_summary_card_title = "上文摘要",
    .ai_question_hint = "点选项，或在下方直接输入你的答案",
    .ai_question_hint_numbered = "点选项，或在下方输入序号/你的答案",
    .ai_question_answered = "已回答",
    .ai_install_changes = "这条命令会改动你原有的软件：",
    .ai_install_whole = "这条命令会删除或重建你原有的整个环境：",
    .ai_install_slow = "WispTerm 没能及时算出这条命令会不会改动你原有的软件。",
    .ai_install_removed = "移除",
    .ai_install_downgraded = "降级",
    .ai_install_ask = "要照常执行吗？",
    .ai_install_keep = "不执行，保留原有的软件（推荐）",
    .ai_install_keep_hint = "让 AI 换个办法，例如装进单独的新环境",
    .ai_install_go = "照常执行",
    .ai_install_go_hint = "上面列出的软件会被改动",
    .ai_default_changed = "这次操作之后，在新终端里直接输入下面的名字，启动的会是另一个程序：",
    .ai_default_before = "原来：",
    .ai_default_now = "现在：",
    .ai_default_nothing = "找不到",
    .ai_default_ask = "要保留这个变化吗？",
    .ai_default_back = "不保留，仍启动原来的（推荐）",
    .ai_default_back_hint = "新装的软件还在，AI 会告诉你怎么启动它",
    .ai_default_new = "保留，以后用新的",
    .ai_default_new_hint = "原来的要写完整路径才能启动",
    .ai_end_empty = "模型没有给出回答，再问一次也没有。上面的步骤是它已经做过的事。发一条消息可以继续。",
    .ai_end_unchecked = "终端还在忙，没能核对你原有的软件有没有被改动。下次回答之前会再核对一次。",
    .ai_end_garbled = "上面这段文字无法阅读，让模型重写后仍是这样。上面的步骤是它已经做过的事。发一条消息可以继续。",
    .ai_end_too_long = "这次对话超出了模型一次能读的长度，WispTerm 缩短较早的输出后仍然放不下，所以停在这里。上面的步骤是已经做过的事。要继续，请新开一个对话，说明还差什么，或者换一个上下文更长的模型。",
    .ai_tool_call = "工具调用",
    .ai_tool_result = "工具结果",
    .ai_tool_update = "工具更新",
    .ai_steps_suffix = " 个步骤",
    .ai_thinking_title = "思考",
    .ai_approve_prefix = "允许运行 ",
    .ai_approve_suffix = "？",
    .ai_approve_hint = "Enter/Y 运行，Esc/N 拒绝",
    .ai_model_no_profiles = "尚未配置 AI 配置。请在 设置 → AI 配置 中新建。",
    .ai_model_unknown_profile = "没有同名的 AI 配置，请从列表中选择。",
    .sl_ai_model = "模型",
    .sl_ai_system = "系统提示",
    .sl_ai_thinking = "思考",
    .sl_ai_effort = "推理强度",
    .sl_ai_stream = "流式",
    .sl_ai_agent_field = "智能体",
    .sl_ai_protocol = "协议",
    .sl_ai_max_tokens = "最大输出 Token",
    .sl_magpie_context = "Magpie · 上下文：",
    .sl_hint_magpie_form = "Magpie · 上下文未知 · 可在 magpie.json 配置选项",
    .sl_ai_vision = "视觉",
    .sl_ai_command = "登录",
    .sl_ssh_server_name = "服务器名称",
    .sl_ssh_ip_host = "IP / 主机",
    .sl_ssh_user = "用户",
    .sl_ssh_password = "密码",
    .sl_ssh_port = "端口",
    .sl_ssh_jump_host = "跳板机",
    .sl_ssh_proxy_type = "网络代理",
    .sl_ssh_proxy_host = "代理主机",
    .sl_ssh_proxy_port = "代理端口",
    .sl_ssh_proxy_none = "不使用代理",
    .sl_ssh_proxy_invalid = "代理配置无效：选择 SOCKS5/HTTP，填写不含协议前缀的主机和 1-65535 端口",
    .sl_ssh_proxy_jump_conflict = "暂不支持同时使用网络代理和 SSH 跳板机，请选择一种连接路径",
    .sl_ssh_auth_method = "认证方式",
    .sl_ssh_identity_file = "密钥文件",
    .sl_mode_chat = "对话",
    .sl_default_suffix = "（默认）",

    .cmd_palette_filter_placeholder = "执行命令或选择主题…",
    .cmd_palette_no_sessions = "没有已保存的副驾会话",
    .session_groups = .{ "等待处理", "工作中", "已完成", "空闲" },
    .session_states = .{ "空闲", "空闲", "工作中", "需要授权", "等待回答", "已停止", "失败", "已完成" },
    .sessions_search = "搜索智能体会话…",
    .sessions_hint = "↑↓ 选择   Enter 跳转   Esc 关闭",
    .sessions_empty = "暂无活跃会话。请在终端中启动智能体。",
    .sessions_no_match = "没有匹配的会话",
    .sessions_gone = "此会话已关闭",
    .undo_empty = "没有可恢复的标签页或分屏",
    .undo_failed = "无法恢复标签页或分屏",
    .cmd_palette_sidebar_tag = "侧栏",
    .cmd_palette_group_today = "今天",
    .cmd_palette_group_yesterday = "昨天",
    .cmd_palette_group_past_week = "过去7天",
    .cmd_palette_group_earlier = "更早",
    .cmd_palette_source_all = "全部",
    .cmd_palette_source_sidebar = "侧栏",
    .cmd_palette_source_tab = "标签页",
    .cmd_palette_history_search_placeholder = "搜索副驾历史",
    .copilot_picker_title = "副驾对话（上下选择，回车打开，Delete 删除，Esc 关闭）",
    .copilot_picker_new = "+ 新建对话",

    .toast_enable_weixin_first = "请先启用 weixin-direct-enabled，然后重启 WispTerm",
    .toast_wechat_login_failed = "微信登录启动失败",
    .toast_wechat_poller_already_running = "微信轮询已在运行",
    .toast_wechat_start_failed = "微信启动失败",
    .toast_wechat_binding_saved_stopped = "已保存微信绑定；轮询已停止",
    .toast_wechat_not_active = "微信直连未激活",
    .toast_wechat_login_waiting = "微信登录仍在等待",
    .toast_wechat_poller_already_stopped = "微信轮询本就已停止",
    .toast_wechat_unbind_failed = "微信解绑失败",
    .toast_wechat_unbound = "微信已解绑",
    .toast_copied_prefix = "已复制（",
    .toast_copied_bytes_suffix = " 字节）",

    .tt_downloading = "正在下载",
    .tt_downloaded = "已下载",
    .tt_download_failed = "下载失败",
    .tt_download_interrupted = "下载中断",
    .tt_download = "下载",
    .tt_uploading = "正在上传",
    .tt_uploaded = "已上传",
    .tt_upload_failed = "上传失败",
    .tt_upload_interrupted = "上传中断",
    .tt_upload = "上传",

    .shortcuts_heading = "键盘快捷键",
    .shortcuts_hint = "按任意键或点击隐藏",
    .shortcuts_unbound = "未绑定",

    .quick_ai_form_title = "快速配置 AI",
    .quick_ai_register_row = "1. 去 platform.deepseek.com 注册（回车打开）",
    .quick_ai_tutorial_row = "2. 打开配置教程（回车打开）",
    .quick_ai_verify_row = "校验并保存",
    .quick_ai_status_idle = "粘贴 API key 后点校验。",
    .quick_ai_status_verifying = "校验中…",
    .quick_ai_status_empty = "请先粘贴 API Key。",
    .quick_ai_status_invalid = "API key 无效，请检查后重试。",
    .quick_ai_status_network = "网络错误，请检查网络后重试。",
    .quick_ai_status_full = "AI 配置数量已满，请删除一个后重试。",
    .toast_quick_ai_done = "AI 配置完成，DeepSeek 已就绪。",

    .feishu_form_title = "飞书 bot 配置",
    .feishu_form_enabled = "启用",
    .feishu_form_international = "国际版 (Lark)",
    .feishu_form_app_id = "App ID",
    .feishu_form_app_secret = "App Secret",
    .feishu_form_secret_set_hint = "已设置，留空保留",
    .feishu_form_save = "保存",
    .feishu_form_scan = "扫码创建应用",
    .feishu_form_scan_hint = "用飞书扫码自动获取 app_id/secret",
    .toast_feishu_restart = "飞书配置已更新，重启 WispTerm 生效",
    .toast_feishu_scan_failed = "创建应用失败，请重试",
    .toast_feishu_scan_success = "应用已创建，凭据已回填，请保存",

    .recipe_form_title = "保存工作区 Recipe",
    .recipe_form_hint = "输入名称，回车保存",
    .recipe_name_label = "名称：",
    .recipe_save_row = "保存 Recipe",
    .toast_recipe_save_failed = "保存 Recipe 失败",
    .toast_recipe_invalid_name = "Recipe 名称无效",
    .toast_recipe_name_taken = "同名 Recipe 已存在",
    .toast_recipe_import_failed = "导入 Recipe 失败（文件无效）",
    .toast_recipe_restore_failed = "Recipe 恢复失败",
    .toast_recipe_ai_failed = "部分 AI 标签页无法恢复",
    .toast_recipe_open_hint = "在命令面板输入 Recipe 名称并回车即可打开",
    .toast_password_copied = "已复制密码：",
    .toast_sync_started = "正在与网盘同步…",
    .toast_sync_setup_first = "请先设置同步：填写网盘信息和同步口令",
    .toast_ssh_latency_requires_ssh = "请先打开一个 WispTerm SSH 会话",
    .toast_ssh_latency_jump_unsupported = "Ping 暂不支持测量经过跳板机或网络代理的 SSH 路径",
    .toast_paste_image_empty = "剪贴板里没有图片或文本",
    .toast_paste_image_pasted_text = "剪贴板里没有图片，已改为粘贴文本",
    .toast_paste_image_failed = "无法读取剪贴板中的图片",
    .toast_paste_image_too_large = "图片过大，已忽略",
    .toast_paste_image_no_vision = "当前模型未开启图像识别，已忽略图片",
    .ssh_latency_on = "已开启",
    .ssh_latency_off = "已关闭",
};

// Set once at startup before any UI thread exists (see main.zig startup wiring).
// Not thread-safe; do not call setLang after App.init.
var current: *const Strings = &en;
var active_lang: Lang = .en;

/// 当前语言的文案表。调用点：`i18n.s().language_name`。
pub fn s() *const Strings {
    return current;
}

pub fn lang() Lang {
    return active_lang;
}

pub fn setLang(l: Lang) void {
    active_lang = l;
    current = switch (l) {
        .en => &en,
        .zh_CN => &zh_CN,
    };
}

/// config `language` 取值。auto = 跟随系统 locale。
pub const LanguageSetting = enum {
    auto,
    en,
    zh_CN,

    /// 解析 config 值；大小写/分隔符兼容；未知返回 null。
    pub fn parse(value: []const u8) ?LanguageSetting {
        var buf: [16]u8 = undefined;
        if (value.len > buf.len) return null;
        for (value, 0..) |c, i| {
            buf[i] = switch (c) {
                'A'...'Z' => c + 32, // tolower
                '_' => '-',
                else => c,
            };
        }
        const v = buf[0..value.len];
        if (std.mem.eql(u8, v, "auto")) return .auto;
        if (std.mem.eql(u8, v, "en")) return .en;
        if (std.mem.eql(u8, v, "zh-cn") or std.mem.eql(u8, v, "zh")) return .zh_CN;
        return null;
    }
};

/// 把 locale 标签（如 "zh_CN.UTF-8" / "en_US" / "zh"）映射到支持的语言。
/// 以 "zh" 开头（不分大小写）→ zh_CN；其余 → en。
/// 注意：这里对 `zh*` 是宽松前缀匹配（自动检测应尽量识别中文，含 zh_TW），
/// 与 `LanguageSetting.parse` 的严格匹配（显式 `zh-TW` 视为非法并告警）有意不同。
pub fn langFromLocaleTag(tag: []const u8) Lang {
    if (tag.len >= 2) {
        const a = tag[0];
        const b = tag[1];
        const la = if (a >= 'A' and a <= 'Z') a + 32 else a;
        const lb = if (b >= 'A' and b <= 'Z') b + 32 else b;
        if (la == 'z' and lb == 'h') return .zh_CN;
    }
    return .en;
}

// Windows 在 env 缺失 LANG/LC_* 时，从用户界面语言（LANGID）兜底。
// 主语言号 = LANGID & 0x3FF；LANG_CHINESE = 0x04。仅由 Windows 构建验证，
// 原生（Linux）测试不覆盖此分支。
extern "kernel32" fn GetUserDefaultUILanguage() callconv(.winapi) u16;

/// 读系统 locale 环境变量（LC_ALL → LC_MESSAGES → LANG），映射到语言。
/// 都读不到时：Windows 回落到 GetUserDefaultUILanguage，其余平台 → en。
/// 调用方提供 allocator；本函数内部释放临时串。
pub fn detectSystemLang(allocator: std.mem.Allocator) Lang {
    const vars = [_][]const u8{ "LC_ALL", "LC_MESSAGES", "LANG" };
    for (vars) |name| {
        const val = app_io.environ().getAlloc(allocator, name) catch |err| switch (err) {
            error.OutOfMemory => return .en, // allocator exhausted; safe fallback
            else => continue, // missing var / invalid encoding → try next
        };
        defer allocator.free(val);
        if (val.len == 0) continue;
        return langFromLocaleTag(val);
    }
    if (builtin.os.tag == .windows) {
        if ((GetUserDefaultUILanguage() & 0x3ff) == 0x04) return .zh_CN; // LANG_CHINESE
    }
    return .en;
}

/// 按优先级解析最终语言：config 显式值优先；auto 跟随系统 locale；
/// 任何不可解析情形回退 en。
pub fn resolve(allocator: std.mem.Allocator, setting: LanguageSetting) Lang {
    return switch (setting) {
        .en => .en,
        .zh_CN => .zh_CN,
        .auto => detectSystemLang(allocator),
    };
}

/// 启动时调用一次：解析 config 的 language 设定并设置当前语言。
pub fn applyConfig(allocator: std.mem.Allocator, setting: LanguageSetting) void {
    setLang(resolve(allocator, setting));
}

/// 命令中心标题的本地化覆盖。en（及未来源语言）返回 null，调用点用英文原表值。
pub fn commandTitle(action: CommandAction) ?[]const u8 {
    if (active_lang != .zh_CN) return null;
    return switch (action) {
        .new_tab => "新建会话",
        .load_openssh_config => "导入 OpenSSH 配置",
        .new_agent => "新建副驾",
        .toggle_ai_copilot => "开 / 关 Copilot",
        .send_to_copilot => "发送给 Copilot",
        .manage_ai_profiles => "管理 AI 配置",
        .manage_mcp_servers => "MCP 服务器",
        .select_agent_history => "副驾历史",
        .agent_sessions => "智能体会话",
        .undo_close => "撤销关闭",
        .fork_session => "分叉会话",
        .split_right => "向右分屏",
        .split_down => "向下分屏",
        .split_left => "向左分屏",
        .split_up => "向上分屏",
        .focus_previous => "上一个面板",
        .focus_next => "下一个面板",
        .equalize_splits => "均分面板",
        .transpose_split => "切换分屏方向",
        .close_split_or_tab => "关闭面板 / 标签页",
        .toggle_sidebar => "切换侧边栏",
        .toggle_file_explorer => "切换文件浏览器",
        .toggle_ssh_latency => "开 / 关 SSH 延迟显示",
        .toggle_browser_panel => "切换浏览器",
        .open_jupyter_panel => "打开 Jupyter",
        .toggle_quake => "切换下拉终端",
        .open_settings => "设置",
        .show_shortcuts => "键盘快捷键",
        .open_config => "打开配置文件",
        .font_size_decrease => "减小字号",
        .font_size_increase => "增大字号",
        .toggle_maximize => "切换最大化",
        .copy_remote_key => "复制远程密钥",
        .pair_controlling_device => "配对控制设备",
        .add_remote_device => "添加远程设备",
        .connect_wechat => "连接微信",
        .start_wechat => "微信：启动",
        .stop_wechat => "微信：停止",
        .wechat_status => "微信：状态",
        .unbind_wechat => "微信：解绑",
        .configure_feishu => "飞书：配置",
        .quick_configure_ai => "设置：快速配置 AI",
        .export_ai_chat_markdown => "导出副驾 Markdown",
        .export_ai_chat_markdown_clean => "导出副驾 Markdown 精简版",
        .show_version => "版本",
        .check_for_updates => "检查更新",
        .download_update => "下载更新",
        .install_update => "立即更新",
        .open_latest_release => "打开最新发布",
        .show_whats_new => "更新内容",
        .show_integration_prompt => "安装集成",
        .open_memory_center => "记忆中心",
        .open_conversation_center => "对话中心",
        .open_skill_center => "技能中心",
        .open_port_forwarding => "端口转发",
        .split_preview => "分屏预览",
        .run_memory_digest_now => "立即运行记忆摘要",
        .show_prompt_queue => "查看 Prompt 队列",
        .clear_prompt_queue => "清空 Prompt 队列",
        .star_repo => "给项目点个 Star（赞一个）",
        .save_workspace_recipe => "保存工作区 Recipe",
        .open_recipe => "打开 Recipe",
        .import_recipe => "导入 Recipe",
        .export_recipe => "导出 Recipe",
        .open_password_store => "密码库",
        .open_sync => "同步",
        .sync_now => "立即同步",
    };
}

/// 命令中心详情的本地化覆盖。约定同 commandTitle。
/// 注意：命令面板当前只渲染 title，不渲染 detail —— 这些译文仅用于过滤匹配
///（让 zh 用户能用中文搜索命中），UI 上不直接显示。
pub fn commandDetail(action: CommandAction) ?[]const u8 {
    if (active_lang != .zh_CN) return null;
    return switch (action) {
        .new_tab => "选择 Shell、SSH、WSL、副驾、会话、端口转发、记忆中心或设置",
        .load_openssh_config => "把 ~/.ssh/config 导入为 SSH profile",
        .new_agent => "用默认 AI 配置打开一个新的副驾标签页",
        .toggle_ai_copilot => "在当前标签页的右侧停靠栏打开或关闭 Copilot",
        .send_to_copilot => "把终端选中文本（或最近输出）作为上下文卡片发给 Copilot",
        .manage_ai_profiles => "创建、编辑或删除已保存的 AI 配置",
        .manage_mcp_servers => "添加、编辑、测试或删除 MCP 工具服务器",
        .select_agent_history => "打开命令中心的副驾历史选择器",
        .agent_sessions => "搜索运行中的智能体并跳转到相应分屏",
        .undo_close => "重新打开最近关闭的标签页或分屏",
        .fork_session => "把当前 Copilot 对话复制成一个互不影响的新会话",
        .split_right => "在右侧创建一个面板",
        .split_down => "在下方创建一个面板",
        .split_left => "在左侧创建一个面板",
        .split_up => "在上方创建一个面板",
        .focus_previous => "把焦点移到上一个面板",
        .focus_next => "把焦点移到下一个面板",
        .equalize_splits => "重置当前标签页的分屏大小",
        .transpose_split => "把当前分屏在左右布局和上下布局之间切换",
        .close_split_or_tab => "关闭当前面板或标签页；再按一次关闭最后一个面板",
        .toggle_sidebar => "显示或隐藏标签页侧边栏",
        .toggle_file_explorer => "显示或隐藏文件浏览器（右侧停靠栏的文件页，或左侧面板）",
        .toggle_ssh_latency => "每 5 秒显示当前 SSH 服务器的 Ping 往返延迟 RTT",
        .toggle_browser_panel => "为本地或 SSH 网址打开已配置的浏览器",
        .open_jupyter_panel => "打开面板并粘贴正在运行的 Jupyter 网址（本地或 SSH）",
        .toggle_quake => "显示或隐藏下拉式终端窗口",
        .open_settings => "打开设置页",
        .show_shortcuts => "显示快捷键参考浮层",
        .open_config => "打开 WispTerm 配置文件",
        .font_size_decrease => "把终端文字调小",
        .font_size_increase => "把终端文字调大",
        .toggle_maximize => "最大化或还原窗口",
        .copy_remote_key => "复制当前 WispTerm 远程会话密钥",
        .pair_controlling_device => "允许另一台 WispTerm 通过中继控制这台电脑",
        .add_remote_device => "粘贴配对码，添加一台可以从这里控制的 WispTerm",
        .connect_wechat => "扫码连接微信直连控制",
        .start_wechat => "用已保存的微信绑定开始轮询",
        .stop_wechat => "停止轮询并保留已保存的微信绑定",
        .wechat_status => "显示微信直连连接状态",
        .unbind_wechat => "清除已存储的微信直连绑定",
        .configure_feishu => "填写飞书 bot 的 App ID 和 App Secret",
        .quick_configure_ai => "粘贴一个 DeepSeek API key，自动把 deepseek-flash 配为主模型和 subagent",
        .export_ai_chat_markdown => "把当前 AI 对话保存为 Markdown",
        .export_ai_chat_markdown_clean => "保存用户提问与最终回答（不含思考过程）",
        .show_version => "显示 WispTerm 版本",
        .check_for_updates => "在 GitHub Releases 检查是否有新版本",
        .download_update => "把最新更新下载到「下载」文件夹",
        .install_update => "安装已下载的更新并重启（macOS）",
        .open_latest_release => "打开最新的 WispTerm GitHub Release",
        .show_whats_new => "查看本版本的更新内容",
        .show_integration_prompt => "显示给 Codex、Claude Code 或其他智能体生成 WispTerm hook 的 prompt",
        .open_memory_center => "查看 AI 记住的事实和 Memory Digest 摘要",
        .open_conversation_center => "按日期筛选、预览并继续已保存的对话",
        .open_skill_center => "盘点各服务器上的 Claude Code / Codex 技能",
        .open_port_forwarding => "管理 SSH 端口转发规则",
        .split_preview => "在右侧打开预览面板",
        .run_memory_digest_now => "扫描 AI 对话记录并生成今日摘要",
        .show_prompt_queue => "查看、重排、发送、编辑或删除 AI 忙时排队的 prompt",
        .clear_prompt_queue => "丢弃 AI 忙时排队的全部 prompt",
        .star_repo => "打开 WispTerm 的 GitHub 仓库,给它点个 Star",
        .save_workspace_recipe => "把当前窗口的布局保存为一个命名 Recipe",
        .open_recipe => "把已保存的 Recipe 恢复到新窗口（在这里搜索名称）",
        .import_recipe => "把分享来的 Recipe JSON 文件导入到你的 Recipe 列表",
        .export_recipe => "把当前窗口的布局导出成可分享的 Recipe JSON 文件",
        .open_password_store => "管理加密保存的密码；在这里输入名称并回车即可复制",
        .open_sync => "通过 WebDAV 或同步文件夹，在多台电脑之间端到端加密同步密码库、Agent 历史、SSH 主机和 AI 配置",
        .sync_now => "立即与网盘同步密码库、Agent 历史、SSH 主机和 AI 配置",
    };
}

test "commandTitle/Detail: null on en, zh string on zh_CN" {
    defer setLang(.en);
    setLang(.en);
    try std.testing.expect(commandTitle(.open_settings) == null);
    try std.testing.expect(commandDetail(.open_settings) == null);
    setLang(.zh_CN);
    try std.testing.expectEqualStrings("设置", commandTitle(.open_settings).?);
    try std.testing.expectEqualStrings("打开设置页", commandDetail(.open_settings).?);
}

test "setLang switches the active strings table" {
    defer setLang(.en); // 复位，避免污染其它测试
    setLang(.en);
    try std.testing.expectEqualStrings("English", s().language_name);
    try std.testing.expect(lang() == .en);
    setLang(.zh_CN);
    try std.testing.expectEqualStrings("中文", s().language_name);
    try std.testing.expect(lang() == .zh_CN);
}

test "langFromLocaleTag maps zh* to zh_CN, others to en" {
    try std.testing.expect(langFromLocaleTag("zh_CN.UTF-8") == .zh_CN);
    try std.testing.expect(langFromLocaleTag("zh") == .zh_CN);
    try std.testing.expect(langFromLocaleTag("ZH-cn") == .zh_CN);
    try std.testing.expect(langFromLocaleTag("zh_TW") == .zh_CN); // v1 唯一中文落点
    try std.testing.expect(langFromLocaleTag("en_US.UTF-8") == .en);
    try std.testing.expect(langFromLocaleTag("fr") == .en);
    try std.testing.expect(langFromLocaleTag("") == .en);
    try std.testing.expect(langFromLocaleTag("z") == .en);
}

test "LanguageSetting.parse handles aliases and invalid" {
    try std.testing.expect(LanguageSetting.parse("auto").? == .auto);
    try std.testing.expect(LanguageSetting.parse("en").? == .en);
    try std.testing.expect(LanguageSetting.parse("zh-CN").? == .zh_CN);
    try std.testing.expect(LanguageSetting.parse("zh_CN").? == .zh_CN);
    try std.testing.expect(LanguageSetting.parse("ZH").? == .zh_CN);
    try std.testing.expect(LanguageSetting.parse("de") == null);
    try std.testing.expect(LanguageSetting.parse("") == null);
}

test "applyConfig sets active language" {
    const a = std.testing.allocator;
    defer setLang(.en);
    applyConfig(a, .zh_CN);
    try std.testing.expect(lang() == .zh_CN);
    applyConfig(a, .en);
    try std.testing.expect(lang() == .en);
}

test "resolve: explicit setting beats system; auto follows env-mapping" {
    const a = std.testing.allocator;
    try std.testing.expect(resolve(a, .en) == .en);
    try std.testing.expect(resolve(a, .zh_CN) == .zh_CN);
    // auto 取决于运行环境 env，至少应返回二者之一且不崩溃。
    const auto = resolve(a, .auto);
    try std.testing.expect(auto == .en or auto == .zh_CN);
}

test "toast strings: en source and zh translation both present" {
    defer setLang(.en);
    setLang(.en);
    try std.testing.expectEqualStrings("WeChat not connected", s().toast_wechat_not_connected);
    setLang(.zh_CN);
    try std.testing.expectEqualStrings("微信未连接", s().toast_wechat_not_connected);
    try std.testing.expectEqualStrings("微信轮询已启动", s().toast_wechat_poller_started);
    try std.testing.expectEqualStrings("微信轮询已停止", s().toast_wechat_poller_stopped);
    try std.testing.expectEqualStrings("微信直连已禁用", s().toast_wechat_direct_disabled);
}

test "settings strings: en source and zh translation present" {
    defer setLang(.en);
    setLang(.en);
    try std.testing.expectEqualStrings("Settings", s().settings_title);
    try std.testing.expectEqualStrings("Language", s().settings_language);
    setLang(.zh_CN);
    try std.testing.expectEqualStrings("设置", s().settings_title);
    try std.testing.expectEqualStrings("语言", s().settings_language);
}

test "i18n: history panel strings present in both locales" {
    defer setLang(.en);
    setLang(.en);
    try std.testing.expectEqualStrings("Today", s().cmd_palette_group_today);
    try std.testing.expectEqualStrings("Sidebar", s().cmd_palette_source_sidebar);
    setLang(.zh_CN);
    try std.testing.expectEqualStrings("今天", s().cmd_palette_group_today);
    try std.testing.expectEqualStrings("过去7天", s().cmd_palette_group_past_week);
    try std.testing.expectEqualStrings("侧栏", s().cmd_palette_source_sidebar);
}

test "i18n: AI chat card strings follow the active locale" {
    defer setLang(.en);
    setLang(.en);
    try std.testing.expectEqualStrings("Click an option, or type your answer below", s().ai_question_hint);
    try std.testing.expectEqualStrings("Tool update", s().ai_tool_update);
    try std.testing.expectEqualStrings("Answered", s().ai_question_answered);
    setLang(.zh_CN);
    try std.testing.expectEqualStrings("点选项，或在下方直接输入你的答案", s().ai_question_hint);
    try std.testing.expectEqualStrings("工具更新", s().ai_tool_update);
    try std.testing.expectEqualStrings("已回答", s().ai_question_answered);
}
