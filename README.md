English | [简体中文](README.zh-CN.md)

# WispTerm

<p>
<a href="https://github.com/xuzhougeng/wispterm/releases"><img src="https://img.shields.io/badge/Windows-supported-0078D4" alt="Windows supported"></a>
<a href="https://github.com/xuzhougeng/wispterm/releases"><img src="https://img.shields.io/badge/macOS-supported-000000" alt="macOS supported"></a>
<a href="https://github.com/xuzhougeng/wispterm/releases"><img src="https://img.shields.io/badge/Linux-experimental-FCC624" alt="Linux experimental"></a>
<a href="https://github.com/xuzhougeng/wispterm/blob/main/LICENSE"><img src="https://img.shields.io/github/license/xuzhougeng/wispterm" alt="License"></a>
<br>
<a href="https://github.com/xuzhougeng/wispterm/stargazers"><img src="https://img.shields.io/github/stars/xuzhougeng/wispterm?style=social" alt="Stars"></a>
<a href="https://github.com/xuzhougeng/wispterm/releases"><img src="https://img.shields.io/github/v/release/xuzhougeng/wispterm?include_prereleases" alt="Release"></a>
<a href="https://github.com/xuzhougeng/wispterm/releases"><img src="https://img.shields.io/github/downloads/xuzhougeng/wispterm/total" alt="Downloads"></a>
<a href="https://github.com/xuzhougeng/wispterm/commits/main"><img src="https://img.shields.io/github/last-commit/xuzhougeng/wispterm" alt="Last commit"></a>
</p>

**WispTerm** is a cross-platform terminal workspace for remote development and AI agent workflows. It is written in Zig and powered by [libghostty-vt](https://github.com/ghostty-org/ghostty) for terminal emulation.

> [!NOTE]
> WispTerm ships for **Windows** and **macOS** (Apple Silicon and Intel). A
> **Linux** AppImage is published for community testing and remains
> experimental.
>
> The macOS app runs on **macOS 13 Ventura or later**. **macOS 12 Monterey is
> best-effort**: the app is built for it and CI rejects newer APIs, but no CI
> runner can launch macOS 12, so it is not tested there.

## Features

- **Ghostty's terminal emulation** - uses libghostty-vt for VT parsing and terminal state
- **Native font discovery** - find system fonts by name via DirectWrite, CoreText, or fontconfig, with per-glyph fallback for missing characters
- **FreeType rendering** - high-quality glyph rasterization with Ghostty-style font metrics
- **Sprite rendering** - box drawing, block elements, braille patterns, powerline symbols
- **Theme support** - Ghostty-compatible theme files, 450+ themes built in (default: Poimandres)
- **Background image and shaders** - wallpaper blending plus Ghostty-compatible GLSL post-processing
- **Splits and tabs** - vertical/horizontal splits, tab strip, focus-follows-mouse, equalize sizes
- **File Explorer and previews** - browse local, WSL, and SSH files; preview Markdown/text/tables/images/PDFs without leaving the terminal
- **Embedded browser panel** - open web URLs in a side WebView2 (Windows) or WKWebView (macOS) panel when available, with persistent SSH loopback port forwarding for profile sessions
- **SSH port forwarding manager** - silently manage local and reverse SSH forwarding rules from a dedicated tab
- **AI Agent sessions** - launch OpenAI-compatible Agent tabs, configure profiles, restore history, export Markdown transcripts, and distill reusable local skills
- **Command-center Copilot History** - search saved AI Chat and Copilot sidebar conversations, grouped by date, with source filters for sidebar vs tab sessions. Open **Conversation Center** from the picker for date filters, transcript preview, and resume
- **In-session model switching** - use `/model` or click the model label to move an active AI chat/Copilot session to another saved profile with a context summary handoff
- **Prompt queue** - prompts submitted while a Copilot request is running are queued and auto-sent in order when the session goes idle. Enter on the queue panel sends the selected follow-up into the conversation now (as guidance, like Codex / Claude Code / Grok); Esc returns it to the input to edit. You can also reorder or drop entries, and the command palette can show or clear the queue
- **Send to Chat** - send the terminal selection (or recent output tail) to Copilot as a collapsible context card, via the command palette or a bindable `send_to_copilot` keybind action
- **Fork session** - duplicate an AI conversation at any rewind point (rewind picker `f`, or whole-session from the command palette) to explore alternative approaches with shared history
- **Workspace recipes** - save the current window's tab/split layout as a named recipe, restore it into a new window from the command palette, and export/import recipe JSON files to share setups
- **Password store** - a Settings-style page (Command Center → Password Store) for root/mysql/... secrets, encrypted on disk with the key in the macOS Keychain / Windows DPAPI; passwords stay hidden until you reveal or copy one, and the agent types one into a terminal password prompt with `password_input` after an explicit approval prompt, without ever seeing it or leaving it in the chat history
- **Encrypted sync** - keep the Password Store, Agent history, SSH hosts and AI profiles in sync across computers through WebDAV (坚果云, Nextcloud, Synology, …) or a synced folder (OneDrive, iCloud Drive, Dropbox), end-to-end encrypted with a sync passphrase and merged item by item; see [Sync](docs/sync.md)
- **AI history browser** - browse local, WSL, and SSH Codex / Claude Code / Kimi Code / OpenCode history and resume sessions from their original project directories
- **Agent status badges** and desktop notifications tell you when Claude Code, Codex, Gemini CLI and other agents need input or finish. WispTerm checks OSC 7501 program reports first, then agent hooks, then herdr's screen detection rules (`agent-screen-detection`).
- **Terminal automation** with [wisptermctl](docs/agent-control.md) lets you run labeled jobs, wait for their exit codes and stream activity as JSON.
- **Claude Code and Codex** can identify their own pane and coordinate other terminals with the [WispTerm skill and session hooks](docs/agent-control.md#claude-code-and-codex-integration). Install with `wisptermctl skill setup`.
- **[Program Resume](docs/agent-control.md#program-resume)** reopens local Claude Code and Codex conversations in their original splits and project directories when session hooks, local control and startup restore are enabled. An uncertain match leaves an ordinary shell.
- **Kitty Graphics protocol** - display inline images and PDFs from remote shells via `imgcat.py` / `pdfcat.py`
- **Opt-in remote access** - share a session key over a Cloudflare-hosted relay (disabled by default)

## Architecture

[![WispTerm architecture: native hosts, shared Zig application and terminal core, platform services, and optional web remote](docs/assets/wispterm-architecture.svg)](docs/assets/wispterm-architecture.svg)

WispTerm follows [Ghostty's core/runtime separation](https://github.com/ghostty-org/ghostty/blob/main/src/apprt.zig):
native hosts provide windows and events, while shared Zig code coordinates the
workspace and terminal sessions. **libghostty-vt** provides VT parsing and terminal
state; WispTerm owns the rendering pipeline and workspace features. The optional
Remote console connects through a relay and uses xterm.js in the browser.

See the [architecture and host contract](docs/architecture.md) for module boundaries
and the [Remote guide](remote/README.md) for the web console and relay.

## Documentation

- [Configuration](docs/configuration.md)
- [File Explorer and previews](docs/file-explorer.md)
- [AI Agent sessions](docs/ai-agent.md)
- [Magpie model connection](docs/magpie.md)
- [Media, background images, and inline remote images](docs/media.md)
- [SSH port forwarding](docs/port-forwarding.md)
- [Development, architecture, packaging, and releases](docs/development.md)
- [FAQ](docs/faq.md)

## Versions

The desktop app version is the repository root version in `build.zig.zon`
(currently `1.48.0`) and is what `wispterm --version`, release notes, desktop
packages, and the command center `Version` entry use.

The WispTerm Remote web console/relay under `remote/` has an independent npm/web
version (currently `0.32.0`). Desktop releases do not require a Remote version
bump unless the release explicitly includes changes under `remote/`.

## Building

Windows (PowerShell):

```powershell
zig build                         # Debug build for development
zig build -Doptimize=fast  # Optimized build for distribution
Remove-Item -Recurse -Force .\zig-out, .\.zig-cache -ErrorAction SilentlyContinue
```

macOS (building requires macOS 13+ and Zig 0.17.1; the built app also runs on macOS 12, best-effort):

```bash
zig build macos-app -Dtarget=aarch64-macos   # Apple Silicon .app bundle (use x86_64-macos on Intel)
open zig-out/bin/WispTerm.app                  # launch the built app
```

The `Makefile` may still exist as a convenience wrapper, but normal Windows
development should use PowerShell and direct `zig` commands.

For architecture, packaging, and release details, see [Development, architecture, packaging, and releases](docs/development.md).

## Usage

On Windows run `wispterm.exe`; on macOS run `WispTerm.app/Contents/MacOS/WispTerm` (or launch `WispTerm.app` directly — passing CLI flags requires the binary path).

```bash
wispterm [options]

Options:
  --font, -f <name>            Set font (default: JetBrains Mono)
  --font-style <style>         Font weight (default: regular)
                                Options: thin, extra-light, light, regular,
                                         medium, semi-bold, bold, extra-bold, black
  --cursor-style <style>       Cursor shape (default: block)
                                Options: block, bar, underline, block_hollow
  --cursor-style-blink <bool>  Enable cursor blinking (default: true)
  --theme <path>               Load a Ghostty theme file
  --background-image <path>    Image file to render behind the terminal
  --background-opacity <0..1>  Opacity of theme/cell backgrounds (default: 1.0)
  --background-image-mode <m>  fill | fit | center | tile (default: fill)
  --window-height <rows>       Initial window height in cells (default: 0=auto, min: 4)
  --window-width <cols>        Initial window width in cells (default: 0=auto, min: 10)
  --quake-mode <bool>          Enable Quake-style drop-down mode (default: false)
  --keybind <binding>          Configure a shortcut, e.g. global:ctrl+backquote=toggle_quake
  --config <path>              Use this file as the main config
  --config-path <path>         Alias for --config
  --config-file <path>         Include another config file (prefix ? for optional)
  --version, -v                Print the WispTerm version and exit
  --show-config-path           Print the resolved main config path
  --list-fonts                 List available system fonts
  --list-themes                List available themes
  --test-font-discovery        Test platform font discovery
  --help, -h                   Show help
```

Configuration file details are in [Configuration](docs/configuration.md).

On Windows, download `wispterm-windows-setup-vX.Y.Z.exe` from the
[releases page](https://github.com/xuzhougeng/wispterm/releases) for a
per-user install (Start menu shortcut, Add/Remove Programs entry), or a
portable zip to run from any folder. Both are signed and both update in place.

Windows builds include an optional **Open in WispTerm** Explorer context menu for folders and folder backgrounds. Enable it with `Add-Context-Menu.cmd` from a trusted signed bundle; use `Remove-Context-Menu.cmd` to remove it. See [Windows context menu setup](docs/windows-context-menu.md) for signing requirements and installation details.

## Keyboard shortcuts

Default application chords are defined in [`src/keybind.zig`](src/keybind.zig)
and can be remapped with repeated `keybind = ...` lines. Workbench operation
keys support a page scope, so the same key can be configured independently for
File Explorer, Agent History, AI History, Memory Center, Conversation Center,
Port Forwarding, and Skill Center. Modal/editor-local keys remain owned by the
focused overlay or editor.

Example remaps:

```text
keybind = alt+f10=toggle_command_palette
keybind = global:ctrl+backquote=toggle_quake
keybind = file-explorer:r=file_explorer_rename
keybind = port-forwarding:r=port_forwarding_restart
```

Use `keybind = clear` before custom bindings if you want to remove every default,
including scoped workbench bindings, and rebuild the table from scratch. To
confirm the running desktop version, open the command center (`Ctrl+Shift+P` on
Windows, `Cmd+Shift+P` on macOS), type `version`, and press Enter. The command
center is also reachable without the keyboard: the magnifier button next to the
Copilot button in the Windows titlebar, or **View › Open Command Center** in the
macOS menu bar. WispTerm's own titlebar and sidebar buttons appear while the
pointer is over the titlebar or tab sidebar; set `window-show-toolbar = always`
to keep them visible.

Choose **Toggle SSH Latency** in the command center to show the current SSH
host's Ping round-trip time in the titlebar, refreshed every 5 seconds. The
command's metadata column also shows the current reading or On/Off, including
when the titlebar is too narrow to show the full label. Switching sessions or
split focus switches the monitored host; run the command again to stop.
`RTT …` means the first probe is pending; `RTT —` means no reply or probing is
unavailable. This is direct-host ICMP latency, so hosts that block Ping and
SSH routes through `ProxyJump` cannot report a value. The switch is local to
the window, starts off, and uses WispTerm-managed SSH session metadata; local
sessions hide the readout.

> **macOS modifier mapping:** most shortcuts use **Cmd** in place of Ctrl and **Opt** in place of Alt. Two exceptions keep Ctrl to avoid colliding with system shortcuts: **Ctrl+`** (Quake — `Cmd+`` is the system window cycler) and **Ctrl+Tab** / **Ctrl+Shift+Tab** (tab switching — `Cmd+Tab` is the system app switcher).

In Command Center, choose **Agent Sessions** to search this window's live agents.
Sessions that need attention appear first. Use ↑/↓ to select a session, Enter to
focus its pane, or Esc to dismiss the list. Hold **Alt** (**Option** on macOS)
to see the tab shortcuts in the sidebar. The hints follow custom digit bindings.

**Undo Close** (`undo_close`) reopens up to 16 recently closed tabs or splits in
this window, newest first. It uses the saved layout and working directories and
starts fresh shells. Running processes and terminal output are lost on close.
If the original split no longer fits its layout, it reopens in a new tab.
The history excludes tmux-managed tabs and clears when the window closes.

| Action | Windows / Linux | macOS |
| ------ | --------------- | ----- |
| Show/hide Quake drop-down | **Ctrl+`** | **Ctrl+`** |
| Open command center | **Ctrl+Shift+P** | **Cmd+Shift+P** |
| New session (session launcher) | **Ctrl+Shift+T** | **Cmd+Shift+T** |
| New window | **Ctrl+Shift+N** | **Cmd+Shift+N** |
| Toggle tab sidebar | **Ctrl+Shift+B** | **Cmd+Shift+B** |
| Split to the right | **Ctrl+Shift++** | **Cmd+Shift++** |
| Split downward | **Ctrl+Shift+-** | **Cmd+Shift+-** |
| Toggle File Explorer (the right dock's Files tab; the left panel with `file-explorer-position = left`) | **Ctrl+Shift+Alt+E** | **Cmd+Shift+Opt+E** |
| Toggle Copilot (the right dock's Copilot tab, current tab) | **Ctrl+Shift+A** | **Cmd+Shift+A** |
| Pick a saved Copilot conversation to reopen in the sidebar | **Ctrl+Shift+R** | **Cmd+Shift+R** |
| Preview files (Ctrl/Cmd-click in terminal, or double-click in File Explorer) | Ctrl-click | Cmd-click |
| Previous / next image/PDF in gallery (preview focused) | Left / Right | Left / Right |
| Previous / next PDF page (PDF preview focused) | PageUp / PageDown | PageUp / PageDown |
| Download SSH remote file | Ctrl+Shift-click path in SSH output | Cmd+Shift-click path in SSH output |
| Close focused panel, tab, or window | **Ctrl+Shift+W** | **Cmd+W** |
| Reopen the last closed tab or split | **Ctrl+Shift+U** | **Cmd+Shift+U** |
| Maximize or restore window | **Alt+Enter** | **Opt+Enter** |
| Increase / decrease font size | **Ctrl++** / **Ctrl+-** | **Cmd++** / **Cmd+-** |
| Copy terminal selection or AI Chat selection/transcript | **Ctrl+Shift+C** | **Cmd+C** |
| Select from the last terminal click anchor | Shift-click terminal text | Shift-click terminal text |
| Select terminal text while tmux mouse mode is enabled | **Shift-drag** | **Shift-drag** |
| Select part of an AI answer | Drag AI answer text | Drag AI answer text |
| Select and copy part of an AI answer | Shift-drag AI answer text | Shift-drag AI answer text |
| Copy part of an Agent question or option (a plain click still picks the option) | Drag question card text, then **Ctrl+C** (or Shift-drag) | Drag question card text, then **Cmd+C** (or Shift-drag) |
| Select AI Chat input; select transcript when input is empty | **Ctrl+A** in AI Chat | **Cmd+A** in AI Chat |
| Copy AI Chat selection or full transcript | **Ctrl+C** in AI Chat | **Cmd+C** in AI Chat |
| Delete the selected saved Agent session | **D** / **Delete** in Agent History | **D** / **Delete** in Agent History |
| Search saved Copilot History | Type / Backspace in command-center Copilot History | Type / Backspace in command-center Copilot History |
| Cycle Copilot History source filter | Tab in command-center Copilot History | Tab in command-center Copilot History |
| Move selected Copilot History row | Up / Down in command-center Copilot History | Up / Down in command-center Copilot History |
| Reopen selected Copilot History row | Enter in command-center Copilot History | Enter in command-center Copilot History |
| Delete selected Copilot History row | Delete in command-center Copilot History | Delete in command-center Copilot History |
| Open Conversation Center from Copilot History | Click **Open Center** / **对话中心**, or **Ctrl+Enter** | Click **Open Center** / **对话中心**, or **Cmd+Enter** |
| Resume a conversation in Conversation Center | **Enter** | **Enter** |
| Filter Conversation Center by source/date | Left column click, or Left/Right then Up/Down | Left column click, or Left/Right then Up/Down |
| Edit AI History filter | Type / Backspace in AI History | Type / Backspace in AI History |
| Move selected AI History session | Up / Down in AI History | Up / Down in AI History |
| Resume selected AI History session | Enter in AI History | Enter in AI History |
| Preview selected AI History transcript | Space in AI History | Space in AI History |
| Download selected AI History raw file | **D** in AI History | **D** in AI History |
| Export selected AI History transcript as Markdown | **M** in AI History | **M** in AI History |
| Attach selected AI History transcript to Copilot | **A** in AI History | **A** in AI History |
| Refresh local AI History scan | **R** in local AI History | **R** in local AI History |
| Run Memory Digest now | **D** in Memory Center | **D** in Memory Center |
| Toggle a memory source | **Space** in Memory Center → Source settings | **Space** in Memory Center → Source settings |
| Edit AI Chat input cursor | Left/Right/Home/End/Delete/Backspace | Left/Right/Home/End/Delete/Backspace |
| Stop in-flight AI Chat or Agent request | **Esc** in AI Chat while working | **Esc** in AI Chat while working |
| Send a queued follow-up into the conversation now | **Enter** on Queued Prompts | **Enter** on Queued Prompts |
| Return a queued follow-up to the input to edit | **Esc** on Queued Prompts | **Esc** on Queued Prompts |
| Copy selection (right-click) | Right-click a selection | Right-click a selection |
| Paste text | **Ctrl+V**; **Ctrl+Shift+V** also pastes text when the clipboard has no image | **Cmd+V**; **Cmd+Shift+V** also pastes text when the clipboard has no image |
| Paste clipboard image | **Ctrl+Shift+V** | **Cmd+Shift+V** |
| Move focus to adjacent panel | **Alt** + arrow keys (passed through to full-screen apps) | **Opt** + arrow keys (passed through to full-screen apps) |
| Focus panel 1–9 by number | **Ctrl+1**–**9** | **Cmd+1**–**9** |
| Focus previous panel (cycle) | **Ctrl+Shift+[** | **Cmd+Shift+[** |
| Focus next panel (cycle) | **Ctrl+Shift+]** | **Cmd+Shift+]** |
| Equalize split sizes | **Ctrl+Shift+Z** | **Cmd+Shift+Z** |
| Toggle split layout (left-right ↔ top-bottom) | **Ctrl+Shift+L** | **Cmd+Shift+L** |
| Next tab | **Ctrl+Tab** | **Ctrl+Tab** |
| Previous tab | **Ctrl+Shift+Tab** | **Ctrl+Shift+Tab** |
| Switch to tab 1–9 | **Alt+1**–**9** | **Opt+1**–**9** |
| Open visual settings | **Ctrl+,** | **Cmd+,** |

## AI Chat Markdown export

In an active AI Chat or Agent tab, open the command center with `Ctrl+Shift+P`
and run:

- `Export AI Chat Markdown` to save the full transcript, including thinking,
  tool details, and usage metadata.
- `Export AI Chat Markdown Clean` to save a publishing-friendly Markdown file
  with only the user inputs and the final AI answer.

WispTerm opens a save dialog with a `.md` filename. After saving, the
saved path is copied to the clipboard.

## SSH current directory for downloads and uploads

WispTerm can download a relative file path from an SSH terminal output, and upload
dragged files into the interactive SSH shell's current directory, only when the
remote shell reports its current directory with OSC 7. This is the same terminal
convention used by Ghostty shell integration.

If OSC 7 is missing, helper `ssh.exe` / `scp.exe` commands start a fresh SSH
session and usually see the login directory, not the directory you `cd`'d to in
the interactive shell. In that case WispTerm shows `SSH cwd unknown; click for
setup` instead of guessing `~/file`.

Add one of these snippets to the remote shell startup file, then start a new
WispTerm SSH session.

For Bash, add this to `~/.bashrc`:

```bash
__wispterm_report_cwd() {
  printf '\033]7;file://%s%s\a' "${HOSTNAME:-localhost}" "$PWD"
}
PROMPT_COMMAND="__wispterm_report_cwd${PROMPT_COMMAND:+;$PROMPT_COMMAND}"
```

For Zsh, add this to `~/.zshrc`:

```zsh
__wispterm_report_cwd() {
  printf '\033]7;file://%s%s\a' "${HOST:-localhost}" "$PWD"
}
autoload -Uz add-zsh-hook
add-zsh-hook chpwd __wispterm_report_cwd
add-zsh-hook precmd __wispterm_report_cwd
```

For Fish, add this to `~/.config/fish/config.fish`:

```fish
function __wispterm_report_cwd --on-variable PWD
    printf '\e]7;file://%s%s\a' (hostname) (string escape --style=url $PWD)
end
__wispterm_report_cwd
```

## Credits

- Original project: [arya-s/phantty](https://github.com/arya-s/phantty) - the
Zig + libghostty-vt foundation and the Windows terminal core. WispTerm builds on
that base and layers additional features on top: an embedded browser
panel, a file explorer with Markdown/text/table/image/PDF preview, AI Agent sessions
with Markdown export, an opt-in remote-access client, Kitty Graphics image
protocol support, and a configurable background image.
- Terminal emulation: [ghostty-org/ghostty](https://github.com/ghostty-org/ghostty)
via `libghostty-vt`.
- Image decoding: [stb_image](https://github.com/nothings/stb) (vendored
through the ghostty dependency).

## License

MIT

## Star History

<a href="https://star-history.com/#xuzhougeng/wispterm&Date">
  <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=xuzhougeng/wispterm&type=Date" />
</a>

## Citation

Xu, Z.-G. (2026). *WispTerm* (Version 1.48.0) [Computer software]. Zenodo.
https://doi.org/10.5281/zenodo.20660541

Copyable acknowledgment template:

```text
We used WispTerm as part of our computational environment for life sciences data
analysis, remote computing workflows, reproducible command-line processing, and
the organization of related literature and analysis code.

Xu, Z.-G. (2026). WispTerm (Version 1.48.0) [Computer software]. Zenodo.
https://doi.org/10.5281/zenodo.20660541
```
