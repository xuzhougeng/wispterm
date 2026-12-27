# Configuration

WispTerm uses a Ghostty-compatible config file format (`key = value` pairs). The
main config path is resolved in this order:

1. `--config <path>` or `--config-path <path>`
2. `wispterm.conf` next to the executable (portable profile, Windows only)
3. Platform config directory:
   - **Windows:** `%APPDATA%\wispterm\config`
   - **macOS:** `~/Library/Application Support/wispterm/config`
   - **Linux:** `$XDG_CONFIG_HOME/wispterm/config` (fallback: `~/.config/wispterm/config`)

Press `Ctrl+,` (`Cmd+,` on macOS) to open the visual Settings page. Advanced
users can run **Open Config** from the command center to edit the raw file, or
run `wispterm --show-config-path` to print the resolved path.

CLI flags override config file values (last wins). `config-file = extra.conf`
and `--config-file extra.conf` include additional config files; they do not
change the main config path.

## Example Config

```text
font-family = Cascadia Code
font-style = regular
font-size = 14
cursor-style = bar
cursor-style-blink = true
theme = Poimandres
window-height = 32
window-width = 120
quake-mode = false
# Windows Git Bash example:
# shell = "C:\Program Files\Git\bin\bash.exe" --login -i
keybind = global:ctrl+backquote=toggle_quake
keybind = ctrl+shift+p=toggle_command_palette
scrollback-limit = 10000000
url-open-mode = embedded
custom-shader = path/to/shader.glsl
background-image = C:\Users\me\Pictures\wallpaper.png   # Windows example; use /Users/me/Pictures/wallpaper.png on macOS
background-opacity = 0.85
background-image-mode = fill
config-file = extra.conf
auto-update = download
focus-follows-mouse = false
remote-enabled = false
remote-server-url = https://remote.example.com
remote-relay-key = the-key-of-your-relay
remote-server-fingerprint = sha256:...
remote-device-name = Workstation
remote-session-key = Workstation
lan-stream-enabled = false
feishu-enabled = false
feishu-app-id = cli_xxx
feishu-app-secret = your-app-secret
```

## Available Keys

| Key                         | Default    | Description                                                                                                                                                                                                             |
| --------------------------- | ---------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `font-family`               | `JetBrains Mono`| Font family name (the embedded JetBrains Mono is used when it is not installed)                                                                                                                                         |
| `font-style`                | `regular`  | Font weight: `thin`, `extra-light`, `light`, `regular`, `medium`, `semi-bold`, `bold`, `extra-bold`, `black`                                                                                                            |
| `font-size`                 | `13`       | Font size in points                                                                                                                                                                                                     |
| `cursor-style`              | `block`    | Cursor shape: `block`, `bar`, `underline`, `block_hollow`                                                                                                                                                               |
| `cursor-style-blink`        | `true`     | Enable cursor blinking                                                                                                                                                                                                  |
| `theme`                     | *(none)*   | Theme name or absolute path (453 Ghostty themes built-in)                                                                                                                                                               |
| `custom-shader`             | *(none)*   | Path to a GLSL post-processing shader                                                                                                                                                                                   |
| `background-image`          | *(none)*   | Path to an image (PNG/JPG/BMP/GIF/TGA) rendered behind the terminal                                                                                                                                                     |
| `background-opacity`        | `1.0`      | Opacity of the theme tint over the wallpaper (0.0 = image only, 1.0 = image hidden)                                                                                                                                     |
| `background-image-mode`     | `fill`     | Image scaling: `fill`, `fit`, `center`, or `tile`                                                                                                                                                                       |
| `window-height`             | `0` (auto) | Initial height in cells (min: 4, 0 = auto 80x24)                                                                                                                                                                        |
| `window-width`              | `0` (auto) | Initial width in cells (min: 10, 0 = auto 80x24)                                                                                                                                                                        |
| `window-show-toolbar`       | `hover`    | When WispTerm's own titlebar and sidebar buttons (sidebar toggle, settings, help, Copilot, command center, new tab) show. `hover` reveals them while the pointer is over the titlebar or tab sidebar of the focused window, then fades them out shortly after it leaves; `always` keeps them visible. Native window controls, the title, and the Update button always show. Named after Ghostty's `window-show-tab-bar`. |
| `quake-mode`                | `false`    | Start as a Quake-style drop-down terminal. The `toggle_quake` keybind hides or shows the same window while preserving terminal state, and the Quake window's size and position are remembered across restarts.            |
| `shell`                     | OS default | Shell command for new local sessions. Windows aliases: `cmd`, `powershell`, `pwsh`, `wsl`; POSIX examples: `sh`, `zsh`, `fish`. You can also use a custom command line such as `"C:\Program Files\Git\bin\bash.exe" --login -i`. |
| `working-directory`         | *(none)*   | Working directory for the first terminal surface. Can also be set with `--working-directory <path>`; empty/unset inherits WispTerm's process cwd.                            |
| `env`                       | *(none)*   | Extra environment variables for every local terminal child (same as Ghostty's `env`). Repeat it: `env = MSYSTEM=CLANG64`, `env = MSYS=winsymlinks:nativestrict`. `env =` alone resets the list, `env = KEY=` removes `KEY`, a later `KEY` overwrites an earlier one. Values win over WispTerm's own `TERM`/`TERM_PROGRAM`; with `shell` this runs an MSYS2 environment. |
| `keybind`                   | defaults   | Configure an application or scoped workbench shortcut. Repeat it as needed. Syntax: `keybind = [scope:]modifier+key=action` or `keybind = global:modifier+key=action`; use `keybind = clear` before custom bindings to remove all defaults. |
| `scrollback-limit`          | `10000000` | Scrollback buffer limit in bytes                                                                                                                                                                                        |
| `url-open-mode`             | `embedded` | Where web URLs open: `embedded` uses the right-side browser panel when available (WebView2 on Windows, WKWebView on macOS), while `system-browser` always opens the system default browser. SSH loopback URLs keep local port forwards alive for either mode. |
| `restore-tabs-on-startup`   | `false`    | Save the layout, directories and Pi JSONL paths in `session.json` on close and restore them on next launch. With local control and session hooks, [Program Resume](agent-control.md#program-resume) also saves and resumes exact local Claude Code and Codex session IDs, and commands started with [`wisptermctl run --persist`](agent-control.md#start-a-command-again-after-a-restart) are started again. SSH reconnects prompt again for passwords. `--working-directory` skips restore. |
| `auto-update`               | `download` | Same key and values as Ghostty. `off`: never check by itself. `check`: check GitHub Releases after startup and show a prompt when a newer version is out. `download`: also download and verify it in the background. On a signed Windows portable install, the titlebar then shows an **Update** button that restarts into the new version (after a confirmation), and quitting installs it, so the next launch runs it. Elsewhere `download` behaves like `check`. |
| `auto-update-check`         | `true`     | Older spelling: `false` turns updates off, like `auto-update = off`.                                                                                                                                                     |
| `config-file`               | *(none)*   | Include another config file (prefix with `?` to make optional)                                                                                                                                                          |
| `ai-default-profile`        | *(none)*   | Saved AI profile name used by New Agent, startup auto-open, remote auto-open, and Copilot defaults. Empty falls back to the first saved profile. `/model` changes only the current session and does not rewrite this key. |
| `http-use-system-proxy`     | `false`    | Enable the AI Proxy setting for model/provider HTTP. Leave off to connect AI requests directly. |
| `http-proxy`                | *(empty)*  | AI Proxy address used when `http-use-system-proxy` is on. Empty uses the system proxy; otherwise `host:port` or `http://host:port`. |
| `research-use-proxy`        | `false`    | Enable the independent proxy for `websearch`, `webread`, and PubMed. |
| `ai-subagent-profile`       | empty      | AI profile name for research subagents and [automatic web reading](ai-agent.md#how-the-agent-reads-a-source). Falls back to the conversation model when unavailable. |
| `research-proxy`            | *(empty)*  | Empty inherits the `http-proxy` address above, including when the AI proxy toggle is off. Enter a value to override it for research tools only. |
| `ai-agent-enabled`          | `false`    | Enable agent tools for AI Chat profiles by default.                                                                                                                                                                     |
| `ai-agent-permission`       | `ask`      | Agent tool permission mode: `ask`, `auto`, or `full`.                                                                                                                                                                   |
| `ai-agent-command-timeout-ms` | `60000`  | Timeout budget for agent shell/SSH commands.                                                                                                                                                                           |
| `ai-agent-output-limit`     | `16384`    | Maximum bytes returned from a single tool result.                                                                                                                                                                      |
| `ai-agent-usage-check`      | `false`    | Experimental: the agent must try the usage it tells you in a new login shell. See [Usage check](ai-agent.md#usage-check-experimental). |
| `ai-agent-install-check`    | `false`    | Ask before the agent downgrades, removes or replaces software you already have, and before a name keeps starting another program, even with `full` permission. See [Install check](ai-agent.md#install-check). |
| `ai-agent-working-dir`      | *(none)*   | Default working directory for agent local commands. Empty leaves it unset.                                                                                                                                              |
| `memory-digest-enabled`     | `false`    | Enable the daily AI conversation memory digest job.                                                                                                                                                                    |
| `memory-digest-profile`     | *(none)*   | Saved AI profile used for memory digest summarization. Empty falls back to the first saved profile.                                                                                                                     |
| `memory-digest-run-after`   | `04:00`    | Local time after which the daily memory digest may run. Format: `HH:MM`.                                                                                                                                                |
| `memory-digest-scan-remote` | `false`    | Include remote sources in the memory digest scan: Windows WSL plus every saved SSH profile. Each source scans Claude Code `~/.claude/projects` and Codex `~/.codex/sessions` history when present.                    |
| `memory-digest-backfill-days` | `7`      | Maximum number of days to backfill on the first or catch-up digest run.                                                                                                                                                 |
| `memory-digest-max-chars`   | `2000`     | Maximum characters retained from a single message before digesting.                                                                                                                                                     |
| `memory-digest-input-budget-chars` | `96000` | Maximum bytes fed to one memory-digest map prompt before chunking.                                                                                                                                                   |
| `copilot-hint`              | `true`     | Show the right-edge summon handle (reopens the right dock on its last tab) and the one-time Copilot shimmer hint. Set to `false` to hide that discovery affordance.                                                     |
| `file-explorer-position`    | `right`    | Where the File Explorer lives: `right` makes it the **Files** tab of the right dock beside Copilot (one shared, remembered dock width; open/closed is remembered per tab); `left` keeps it as the panel next to the tab sidebar. Hot-reloads. Named like Ghostty's `quick-terminal-position`. |
| `desktop-notifications`     | `true`     | Show native desktop notifications for OSC 9 / OSC 777 sequences (macOS notification center, Windows tray balloon toast, Linux `notify-send`). Set to `false` to ignore them entirely (no toast, no bell badge); the plain terminal bell is unaffected. |
| `agent-screen-detection`    | `true`     | Classify terminal agents (Claude Code, Codex, Gemini CLI, Copilot CLI, Kimi, OpenCode, Pi, …) as idle / working / waiting from what they draw on screen when no OSC 7501 record or WispTerm hook marker is available, driving the tab badge and attention notifications. The rules are herdr's detection manifests (`src/terminal_agents/manifests/`). Set to `false` to use only explicit [program reports and hook markers](agent-control.md#program-status-over-osc-7501). |
| `remote-enabled`            | `false`    | Start the shared outbound RemoteClient for this WispTerm instance                                                                                                                                                        |
| `remote-server-url`         | *(none)*   | Cloudflare relay URL, for example `https://remote.example.com`                                                                                                                                                          |
| `remote-relay-key`          | *(none)*   | The key the relay asks for (its `RELAY_KEY`). Leave it out for a relay without one. Stored as plain text. See [Keep others off your relay](../remote/README.md#keep-others-off-your-relay). |
| `remote-server-fingerprint` | *(none)*   | Expected relay fingerprint for server identity pinning                                                                                                                                                                  |
| `remote-device-name`        | *(none)*   | Friendly device name sent with the WispTerm WebSocket pairing                                                                                                                                                            |
| `remote-session-key`        | *(none)*   | Fixed remote session key base. The first local WispTerm instance uses it directly; later concurrently running instances use `_1`, `_2`, `_3`, and so on.                                                                  |
| `agent-control-remote`      | `off`      | Let paired devices control this WispTerm through the relay: `off`, `read` or `write`. With `write` a device can type into any terminal here and start programs. Needs `remote-enabled` and a fixed `remote-session-key`. See [Control another device](agent-control.md#control-another-device). |
| `lan-stream-enabled`        | `false`    | macOS: advertise `_wispterm._tcp` on the local network and serve the WispTerm phone app directly over Wi‑Fi: JPEG frames of the window (`WISP1`) and the relay message stream — terminal and AI Chat — without going through the relay (`WISP2`). The phone authenticates with `remote-session-key` (required). See [LAN direct protocol](#lan-direct-protocol). |
| `lan-stream-source`         | `window`   | What the LAN screen stream (`WISP1`) shows: `window` reads this WispTerm window back from the renderer; `display` captures a whole macOS display with ScreenCaptureKit (macOS 12.3+), scaled to a 1280–1920 px width. `display` needs the Screen Recording permission: the first start shows the system prompt, and until it is granted (or on failure) the stream falls back to `window` and says so in the log. |
| `lan-stream-display`        | `0`        | Display index for `lan-stream-source = display` (0 = main display, in ScreenCaptureKit order). |
| `lan-stream-fps`            | `4`        | Frame-rate cap for the LAN screen stream, 1–30. |
| `feishu-enabled`            | `false`    | Enable the Feishu/Lark long-connection channel. Configure credentials from the command center by typing `feishu`, or set `feishu-app-id` and `feishu-app-secret`; restart required.                                      |
| `feishu-app-id`             | *(none)*   | Feishu app ID (`cli_...`). Falls back to the `FEISHU_APP_ID` environment variable when empty.                                                                                                                            |
| `feishu-app-secret`         | *(none)*   | Feishu app secret. Falls back to the `FEISHU_APP_SECRET` environment variable when empty. Keep this private.                                                                                                             |
| `feishu-allowed-user`       | *(none)*   | Optional Feishu `open_id` allowed to control WispTerm. Empty means no explicit restriction; the first sender is auto-bound as owner.                                                                                       |
| `focus-follows-mouse`       | `false`    | Focus whichever split panel the mouse is over, without clicking.                                                                                                                                                        |
| `confirm-close-running-program` | `true` | Ask for confirmation before closing a panel or tab that is running a full-screen TUI (anything on the alternate screen, such as `vim` or `htop`).                                                                        |
| `right-click-action`        | `copy`     | Right-click behavior in the terminal: `ignore`, `copy`, `paste`, or `copy-or-paste` (copy when a selection exists, otherwise paste).                                                                                   |
| `copy-on-select`            | `false`    | Copy the terminal selection to the clipboard automatically as soon as you select it.                                                                                                                                    |
| `ssh-legacy-algorithms`     | `false`    | Append compatibility options (`ssh-rsa`, old Diffie-Hellman KEX, CBC ciphers) for legacy SSH servers and bastions.                                                                                                      |
| `ssh-advertise-terminal-capabilities` | `false` | Ask OpenSSH to advertise `TERM_PROGRAM=ghostty` and `COLORTERM=truecolor` to the remote SSH session. The server must accept these environment requests. |
| `windows-conpty`            | `auto`     | Windows console host: `auto` prefers the bundled modern ConPTY when `conpty.dll` + `OpenConsole.exe` sit next to `wispterm.exe` (shipped in every Windows package; restores TUI mouse reporting that the in-box ConPTY drops); `system` forces the OS in-box ConPTY. |
| `wispterm-d3d-present`      | `true`     | Windows: present frames via a DXGI flip-model swapchain. Set `false` to force the classic GDI presenter (useful on weak integrated GPUs; since v1.19.1 affected machines also switch automatically).                    |

## Clipboard Behavior with tmux

When tmux or another terminal application enables mouse reporting, hold
**Shift** while dragging to bypass the application and select terminal text in
WispTerm. Copy that selection with **Ctrl+Shift+C** on Windows/Linux or
**Cmd+C** on macOS. Paste text with **Ctrl+V** / **Cmd+V**;
**Ctrl+Shift+V** / **Cmd+Shift+V** pastes an image when present and otherwise
falls back to text.

Right-click actions are configurable rather than shown in a context menu. With
tmux mouse reporting active, use **Shift+right-click** to keep the click local.
For copy when selected and paste otherwise, configure:

```conf
right-click-action = copy-or-paste
```

When `remote-enabled = true`, WispTerm creates one RemoteClient for the running
instance. All tabs and splits publish PTY output through that shared client, and
the generated session key is printed in the debug console and shown in the
in-window remote status pill. Click the remote status pill to copy the active
session key, or use `Copy Remote Key` from the command center.

By default the session key is random for every process. Set
`remote-session-key = mypass` to use predictable keys for multiple concurrent
local WispTerm instances: the first process gets `mypass`, the next gets
`mypass_1`, then `mypass_2`, `mypass_3`, and so on. This only chooses the relay
session key that the remote browser enters; it is separate from the web admin
login password configured on the relay server.

## LAN direct protocol

With `lan-stream-enabled = true` WispTerm (macOS) binds one TCP port on an
OS-assigned number and advertises it over Bonjour as `_wispterm._tcp` with the
instance name `remote-device-name` (or the hostname). The TXT record carries
`caps=stream,msg`; a phone shows the screen-stream entry when `stream` is
present and the terminal / AI Chat entry when `msg` is present. This works with
`remote-enabled = false`: the relay is not involved at all.

Every connection starts with one greeting line, terminated by `\n`:

| Greeting                  | Channel                                                    |
|---------------------------|------------------------------------------------------------|
| `WISP1 <session-key>\n`   | Screen stream: `[u32 big-endian length][JPEG bytes]` frames of the window or the whole display (`lan-stream-source`), at most `lan-stream-fps` per second, until either side closes. |
| `WISP2 <session-key>\n`   | Message channel: newline-delimited JSON, see below.         |

`<session-key>` is the effective `remote-session-key` of that instance (the
same key the relay would use, including a `_1` / `_2` suffix when several
instances run). The greeting must arrive within 3 seconds. A wrong key, an
unknown greeting, or a missing key simply closes the socket without a reply.

### WISP2 message channel

* **Framing.** One JSON object per line, `\n` terminated, UTF-8, in both
  directions. Lines must be compact JSON (no whitespace between tokens, as
  produced by `JSON.stringify` / Foundation's `JSONEncoder`); a line longer than
  1 MiB is discarded. Any bytes that follow the greeting in the same packet are
  already treated as message lines.
* **First message.** Immediately after a successful greeting the computer
  sends the current `layout` message, with the visible screen `snapshot` of
  every surface, so the phone can paint without replaying history. It is sent
  again whenever the layout changes (tab/split/title/AI Chat state).
* **Then.** Exactly the relay messages documented in
  [`remote/README.md` → Relay Messages](../remote/README.md#relay-messages),
  byte-for-byte: the computer sends `layout`, `output-bytes`
  (`encoding: "hex"`) and `open-ai-agent-result`; the phone sends
  `input-bytes` (`surfaceId` + hex `data`) and `open-ai-agent`. Input to an
  `ai_chat` surface (prompts, approval and question replies) goes through
  `input-bytes` with that surface's id, exactly as over the relay.
  A terminal tab also carries `copilot`: the sidebar's `id`, `visible`,
  `snapshot`, `requestInflight` and `requestStopping`. It is a field of the
  tab, not an entry in `surfaces`. `input-bytes` to that id opens the sidebar
  on the tab when it is closed.
* **Heartbeat.** Either side may send `{"type":"ping"}` and must answer the
  other side's ping with `{"type":"pong"}`. The computer pings after 25 seconds
  without outbound traffic and closes the connection when it has received
  nothing at all (not even `pong`) for 90 seconds. A phone should treat a
  missing `pong` the same way.
* **Errors and back-pressure.** There are no error messages: the computer
  closes the socket when the key is wrong, when the message channel is not
  available (no `msg` capability), or when the phone falls more than 1024
  messages / 8 MiB behind, so it never blocks the terminal. A phone should
  reconnect and expect a fresh `layout` first. Unknown message types are
  ignored on both sides.
* **Concurrency.** Any number of phones may hold `WISP1` and `WISP2`
  connections at the same time; each receives every message.

## Settings page

You do not have to edit the config file by hand. Open the command center
(`Ctrl+Shift+P`, `Cmd+Shift+P` on macOS) and run **Settings** to open an in-app
settings page that edits the most common options: font family and size, theme, cursor style
and blink, focus-follows-mouse, restore-tabs-on-startup, the default shell, the
default AI profile, WeChat direct control, and the interface language. A
**Remote** category edits the `remote-enabled`, `remote-server-url`,
`remote-relay-key`, `remote-device-name`, and `remote-session-key` keys (plus
`lan-stream-enabled` on macOS); the relay and session keys are masked once saved. The page also has an **Open raw
config** button for the advanced keys above, and changes are written back to the
same config file. Some options (such as language and every Remote setting) take
effect after a restart.

The **Restore default settings** row resets the settings the page manages back
to their defaults after a confirmation dialog. It only clears the keys exposed on
the settings page; it leaves Quake mode, your saved AI profiles, and custom
`keybind` lines untouched.

## Default Shell and Git Bash

By default, WispTerm follows the current OS account's login shell (for example
`/bin/bash` or `/bin/zsh`). Choose **System default** in Settings to keep this
behavior, or choose a specific shell to override it for new local sessions.
You can also set `shell` in the config file explicitly.
Existing tabs keep their current process; save the config, wait for hot reload
or restart WispTerm, then open a new session.

On Windows, Git Bash should be configured as a command line with double quotes
around the executable path:

```text
shell = "C:\Program Files\Git\bin\bash.exe" --login -i
```

Do not use single quotes, and do not write Windows backslashes as `\\`. WispTerm
config is not JSON, so single quotes and doubled backslashes are treated as
literal characters:

```text
# Wrong
shell = 'C:\\Program Files\\Git\\bin\\bash.exe'
```

That wrong form can make Windows look for an executable whose path includes the
quote characters, which shows up as `Failed to create Surface for new tab`.

## SSH session network proxy

SSH Server profiles support **No proxy**, **SOCKS5**, and **HTTP CONNECT**. These are per-session network routes, separate from the existing SSH **Jump host** and AI/research HTTP proxy settings. Choose the proxy type with the same left/right choice-row controls as the auth method, then enter the proxy host (without a URL scheme) and TCP port. For example, if a local Clash/Mihomo mixed listener is configured at `127.0.0.1:7897`, choose SOCKS5 or HTTP CONNECT and enter that host and port. Use the listener's actual configured port; keep the target SSH server and its port (usually 22) unchanged.

The initial implementation supports proxies without authentication. A SOCKS authentication challenge or HTTP 407 is reported explicitly; SSH passwords/keys still authenticate the target, not the proxy. Network proxy plus ProxyJump is rejected rather than silently choosing one route.

A bundled `wispterm-ssh-proxy` stdio bridge performs the CONNECT handshake, while OpenSSH retains SSH authentication and host-key verification. No `nc`/`corkscrew`, system-proxy changes, TUN, server changes, or disabled host-key checking are needed. Profiles, restored sessions, SCP/remote-file helpers, HTML/SSH tunnels, and port forwarding retain the same route. Keep the bridge beside the application binary when moving a portable build. Proxy failures do not fall back to a direct connection.

This follows MobaXterm's session-level SOCKS proxy workflow and Ghostty's delegation to external OpenSSH, not a reimplementation of SSH. Existing profiles without the added proxy fields retain their previous direct/ProxyJump behavior.

## OpenSSH config import

Open the command center and run **Load OpenSSH Config** to import compatible
entries from `~/.ssh/config` into WispTerm's SSH profiles. WispTerm imports
`Host`, `HostName`, `User`, `Port`, and `ProxyJump`, skips wildcard host
patterns, and does not import passwords. Imported profiles use the
`credentials` auth method, so OpenSSH config, default keys, ssh-agent, and
platform credential providers remain in charge of authentication.

## Keyboard Shortcuts

WispTerm follows Ghostty's `keybind = trigger=action` style for application
shortcuts. Prefix a binding with `global:` when it should be registered as a
native system-wide hotkey (Win32 on Windows, CGEventTap on macOS).

Workbench operation bindings can be scoped to the focused page with
`scope:trigger=action`. This keeps the same key available for different pages;
for example, `R` can rename a file, restart a port forward, or rescan skills.

```text
keybind = alt+f10=toggle_command_palette
keybind = ctrl+shift+t=new_session
keybind = global:ctrl+backquote=toggle_quake
keybind = file-explorer:r=file_explorer_rename
keybind = port-forwarding:r=port_forwarding_restart
keybind = skill-center:r=skill_center_rescan
```

Supported scopes are `file-explorer`, `agent-history`, `ai-history`,
`memory-center`, `conversation-center`, `port-forwarding`, and `skill-center`.
Supported modifiers are `ctrl`, `shift`, `alt`, and `win` (Windows) / `cmd`
(macOS). Common key names include letters, digits, `f1`-`f24`, `backquote`,
`comma`, `plus`, `minus`, `bracket_left`, `bracket_right`, `enter`, `tab`,
`escape`, `delete`, `space`, and arrow keys.

Application actions include `toggle_command_palette`, `toggle_quake`,
`new_session`, `new_window`, `split_right`, `split_down`,
`toggle_file_explorer`, `toggle_sidebar`, `toggle_ai_copilot`,
`close_panel_or_tab`, `toggle_maximize`, `font_size_increase`,
`font_size_decrease`, `copy`, `paste`, `paste_image`, `send_to_copilot`,
`focus_left`, `focus_right`, `focus_up`, `focus_down`, `focus_previous`,
`focus_next`, `equalize_splits`, `transpose_split`, `next_tab`,
`previous_tab`, `switch_tab_1` through `switch_tab_9`, `focus_panel_1` through
`focus_panel_9`, `open_settings`, and `open_config`.

Scoped workbench actions are:

- `file_explorer_download`, `file_explorer_upload_file`, `file_explorer_upload_folder`, `file_explorer_rename`, `file_explorer_new_file`, `file_explorer_new_folder`, `file_explorer_delete`, `file_explorer_refresh`
- `agent_history_delete`
- `ai_history_preview`, `ai_history_scan`, `ai_history_download`, `ai_history_export`, `ai_history_attach`
- `memory_center_toggle_setting`, `memory_center_reload`, `memory_center_run_digest`
- `conversation_center_resume`, `conversation_center_delete`
- `port_forwarding_toggle_selected`, `port_forwarding_new`, `port_forwarding_edit`, `port_forwarding_delete`, `port_forwarding_restart`, `port_forwarding_toggle_autostart`
- `skill_center_preview`, `skill_center_rescan`, `skill_center_deploy`, `skill_center_import`, `skill_center_import_tool`, `skill_center_toggle`, `skill_center_open_url`, `skill_center_select_all`

`keybind = clear` removes all defaults, including scoped workbench defaults,
before subsequent bindings are added. Navigation, text-entry, and terminal-local
keys remain owned by the focused editor or terminal.

## Command Snippets

Command snippets are reusable text payloads you trigger from the command center
(`Ctrl+Shift+P`, `Cmd+Shift+P` on macOS). Selecting one sends its text to the
**active session** — local shell, WSL, PowerShell, or SSH — so a fixed command
lives in WispTerm instead of being re-aliased on every machine you connect to.

Each snippet is one Markdown file under a `snippets/` directory next to your
config file:

- **Windows:** `%APPDATA%\wispterm\snippets\`
- **macOS:** `~/Library/Application Support/wispterm/snippets/`
- **Linux:** `$XDG_CONFIG_HOME/wispterm/snippets/` (fallback: `~/.config/wispterm/snippets/`)

The file name is ignored; the front matter and body define the snippet:

```markdown
---
name: deploy
description: build and ship to production
---
make deploy
```

- `name` — required. The title shown in the command center and what you type to
  filter to it.
- `description` — optional. Extra text that the filter also matches.
- **body** — everything after the front matter. This is the exact text sent to
  the session, byte for byte.

**Run vs. insert:** the body is sent verbatim, so a trailing newline decides
what happens. End the body with a newline (the example above) and the command
runs immediately; remove the final newline and the text is only inserted at the
prompt for you to review and press Enter yourself. Note that many editors add a
trailing newline on save — that is the "run immediately" case.

Snippets are re-read every time you open the command center, so edits show up
without restarting WispTerm.

### Let the Copilot create snippets

You do not have to hand-write the file. Because the AI Copilot already has a
`write_file` tool, you can just ask it:

> Create a WispTerm command snippet named `gs` that runs `git status`. Snippets
> live in `~/Library/Application Support/wispterm/snippets/` as a Markdown file
> with `name:` front matter and the command in the body, ending with a newline
> so it runs on selection.

The Copilot writes the `.md` file for you; open the command center and the new
snippet is already there.

### Memory digest source selection

Open **Memory Center → Source settings** to configure a hierarchy of locations
(local computer, Windows WSL, and individual saved SSH profiles), each followed
by its own indented Codex, Claude Code, Kimi and Grok Build checkboxes. WispTerm
assistant history is available under the local computer only. A server can use
Codex while another uses Claude Code; their choices are independent.

Click a checkbox or use Up/Down and Space. The parent checkbox enables or pauses
collection at that location without discarding its child tool choices. Tools
under a paused location appear dimmed. Changes are saved immediately to
`memory/sources.json` in WispTerm's configuration directory and apply to the
next manual or scheduled digest. Existing summaries are retained.

The saved `sources` array records each location's `id`, `enabled` state and
`providers`. Older flat `locations`/`providers` settings are read compatibly:
each location inherits the old global tool choices, and the first edit saves
the per-location form. Before any saved selection, the existing
`memory-digest-scan-remote` switch determines remote inclusion. Explicit saved
locations take precedence; newly added servers are unchecked.
`memory-digest-enabled` and `memory-digest-profile` still control scheduling
and the summarization model. Kimi reads
`~/.kimi-code/sessions/**/agents/main/wire.jsonl`.

Grok Build reads `~/.grok/sessions/**/updates.jsonl` with sibling
`summary.json` metadata on each selected location. Subagent sessions are
excluded. Grok Build and Kimi are initially unchecked; enable them in Source
settings to include their history. Grok streaming text chunks remain separate
cursor units so resuming an in-progress reply does not lose appended text.

## Magpie model connection

An optional Magpie Agent plugin supplies a separate `~/.config/wispterm/magpie.json`
connection. Restart after connecting, changing models, or disconnecting. See
[Magpie model connection](magpie.md) for activation and preservation of personal profiles.
