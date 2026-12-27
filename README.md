<h1 align="center">
  <img src="docs/assets/wispterm.png" width="84" alt=""><br>
  WispTerm
</h1>

<p align="center">
  <strong>A native terminal for local shells, SSH and coding agents.</strong><br>
  Windows · macOS · Linux (experimental)
</p>

<p align="center">
  <a href="https://github.com/xuzhougeng/wispterm/releases/latest"><strong>Download</strong></a> ·
  <a href="#documentation">Docs</a> ·
  <a href="#keyboard-shortcuts">Shortcuts</a> ·
  <a href="README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <a href="https://github.com/xuzhougeng/wispterm/releases/latest"><img src="https://img.shields.io/github/v/release/xuzhougeng/wispterm?color=5de4c7&amp;labelColor=202431" alt="Latest release"></a>
  <a href="https://github.com/xuzhougeng/wispterm/releases"><img src="https://img.shields.io/github/downloads/xuzhougeng/wispterm/total?color=89ddff&amp;labelColor=202431" alt="Downloads"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/xuzhougeng/wispterm?color=c4b5fd&amp;labelColor=202431" alt="MIT"></a>
</p>

[![WispTerm on Windows showing a Git diff and test results alongside a Markdown build report](docs/assets/wispterm-workspace.png)](docs/assets/wispterm-workspace.png)

## Download

Choose a package from the [latest GitHub release](https://github.com/xuzhougeng/wispterm/releases/latest). The separate `wisptermctl` download is only needed for automation and agent hooks.

- **Windows x64** · Run the **setup** executable for a per-user install, or unzip **portable**. Both update in place.
- **macOS** · Choose the **aarch64** DMG for Apple Silicon or **x86_64** for Intel. macOS 13+ is supported. macOS 12 is best-effort and untested.
- **Linux x86_64** · Make the **AppImage** executable and run it. Linux support is experimental.

<details>
<summary>Windows browser support, graphics fallback and Explorer integration</summary>

Choose **portable-compat** for the bundled WebView2 loader. Try **portable-opengl** if the default Direct3D 11 renderer fails to start or display correctly.

For **Open in WispTerm** on folders and folder backgrounds, run `Add-Context-Menu.cmd` from a trusted signed bundle. Run `Remove-Context-Menu.cmd` to undo it. See [Windows context menu setup](docs/windows-context-menu.md).

</details>

## Features

### Open a file straight from the output

Run `git ls-files` in a project. Hold <kbd>Ctrl</kbd> (<kbd>⌘</kbd> on macOS) and click a file path to open a preview beside the shell. The [file explorer](docs/file-explorer.md) follows the active local, WSL or SSH pane. You can keep a plot, a CSV table and a Markdown report open together.

### Find the agent that needs you

Open **Command Center** with <kbd>Ctrl</kbd> + <kbd>Shift</kbd> + <kbd>P</kbd> (⌘⇧P on macOS). Choose **Agent Sessions** and press Enter to focus a live session. Agents waiting for input come first.

- **Continue a project.** [Program Resume](docs/agent-control.md#program-resume) can reopen local Claude Code and Codex conversations in their original splits on startup. It requires trusted session hooks, local control and startup restore.
- **Ask about an error.** Select output and choose **Send to Chat** to attach it to [Copilot](docs/ai-agent.md). Review the context card before sending your question.
- **Automate a build.** Use [wisptermctl](docs/agent-control.md) to name a pane, run a job, wait for its exit code or stream events as JSON. Local control is off by default.

### Work across machines

Open a remote service in the embedded browser through an [SSH tunnel](docs/port-forwarding.md). Save your tabs and splits as a workspace recipe to use again. [Encrypted sync](docs/sync.md) can carry SSH hosts, AI profiles, passwords and agent history between machines.

### Control another computer

Use the terminals of one computer from another, for example your workstation from your laptop. The computer to be controlled runs WispTerm 1.50 or later on Windows or macOS. The other one needs only [`wisptermctl`](docs/agent-control.md#control-another-device), on Windows, macOS or Linux. They meet at a [relay](remote/README.md) you host yourself.

Any coding agent can do the setup. There are three prompts: one for the relay, one for the computer to be controlled and one for the computer you work from.

**1. The relay.** You need a Linux server and a domain name that points to it. Paste this on the server, or on a computer that can reach it over SSH, and fill in the two lines. Skip it if you already have a relay deployed from WispTerm 1.50 or later. Without a server, you can [deploy to Cloudflare Workers](remote/README.md#option-a--cloudflare-workers) instead.

```text
Deploy a WispTerm Remote relay that my computers can connect through.
Server: <"this machine", or an SSH host such as root@203.0.113.10>
Domain: <relay.example.com>

1. If the server or the domain is not filled in, stop and ask me. Check that the domain resolves to the server and that Docker Compose, nginx and certbot are there. Ask before you install anything or open ports 80 and 443 in a firewall. If a web server already runs there, add this domain to it and leave its other sites alone.
2. On the server, clone https://github.com/xuzhougeng/wispterm and follow section B2 of remote/README.md. If the relay is already installed, update it and keep its .env.
3. For a new relay, write remote/.env yourself, readable only by its owner: ADMIN_USERNAME=admin, a random admin password as ADMIN_PASSWORD_HASH, a random SESSION_SIGNING_SECRET, and a random RELAY_KEY (openssl rand -hex 32), which keeps strangers from using my relay's traffic. Leave RELAY_KEY out if one of my computers has to stay on WispTerm 1.52.0 or earlier, or on wisptermctl 1.0.0: they cannot send it. Ask me if you do not know. Save the password in a file on the server that only its owner can read. Tell me where the password and the key are and how I can copy the key to my clipboard, but do not print any of them.
   If an existing relay has no RELAY_KEY, tell me, but do not add one unless I agree: every computer then has to be given the key and paired again.
4. Get the HTTPS certificate before you enable the nginx config, which refers to it. Ask me for an email address and whether I accept the Let's Encrypt terms. Make sure the certificate renews by itself. Keep port 8787 on 127.0.0.1.
5. Check it with this command. Without a RELAY_KEY the first line must say "101 Switching Protocols", and the timeout after it is normal. With one it must say "401", and "101" once you add the header "Authorization: Bearer <key>"; run that on the server so that the key is read from .env and not printed.
   curl -sSi --http1.1 -m 5 -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' 'https://<domain>/ws/controller?session=check'
   Then give me the relay URL, https://<domain>, and say whether it has a relay key.
```

**2. On the computer to be controlled.** Fill in the first three lines, with the relay URL from step 1.

```text
Set up this computer so that I can control its WispTerm from another computer.
Relay URL: <https://your-relay.example.com>
Access: read   (change to "write" to let the other computer type and run commands)
Name of the other computer: laptop

1. Work on this computer itself, not through SSH. In WSL, use the Windows wisptermctl.exe. If the relay URL is not filled in, stop and ask me.
2. If "wisptermctl --help" does not list "host enable", download the zip from the newest GitHub release of xuzhougeng/wispterm whose tag starts with "wisptermctl-v" (the "v..." releases are the WispTerm app), check it against the sha256 digest in the GitHub releases API, and copy the program for this system to a folder on my user PATH. Ask before you replace one that is there.
3. Run: wisptermctl host enable --relay <relay URL> --access <access>
   If it says that the relay wants a relay key, ask me to copy the key to this computer's clipboard, then run it again with "--relay-key clipboard" added. The key is a secret: do not read the clipboard and do not have me paste it to you. If "--relay-key" is not a known option, wisptermctl is older than 1.1.0; WispTerm itself has to be later than 1.52.0.
4. Run: wisptermctl pair <name of the other computer>
   This puts a pairing code on my clipboard. It works like a password: do not read the clipboard and do not use --print. Tell me to take it to the other computer.
5. If wisptermctl says that WispTerm is not on the relay, ask me to quit and reopen WispTerm. Do not restart it yourself: you may be running inside it. Then "wisptermctl host status" should show "online":true.
```

**3. On the computer you work from.** Nothing to fill in.

```text
Set up this computer so that I can control WispTerm on my other computer with wisptermctl. WispTerm is not needed here.

1. If "wisptermctl --help" does not list "host enable", download the zip from the newest GitHub release of xuzhougeng/wispterm whose tag starts with "wisptermctl-v" (the "v..." releases are the WispTerm app), check it against the sha256 digest in the GitHub releases API, and copy the program for this system to a folder on my user PATH. Ask before you replace one that is there.
2. Ask me to copy the pairing code from the other computer to this computer's clipboard, and wait until I have. It works like a password: do not have me paste it to you, and do not read the clipboard.
3. Run: wisptermctl add ws --clipboard
4. Run: wisptermctl --remote ws panes
   If it lists the other computer's panes, it works.
```

After that, ask your agent for what you need, for example: *use `wisptermctl --remote ws` to run the tests on my workstation and tell me the exit code*. A device with **write** access can run any command on the other computer, so pair only computers you trust. See [Control another device](docs/agent-control.md#control-another-device) for the commands, permissions and how to remove a pairing.

<details>
<summary>Terminal rendering, agent tools and privacy</summary>

- **Terminal.** WispTerm is written in Zig and uses [libghostty-vt](https://github.com/ghostty-org/ghostty). Native font discovery, FreeType and custom sprites handle text, fallback glyphs and box drawing. Pick from 450+ themes, add a background image or use GLSL shaders. [Kitty graphics](docs/media.md) displays images and PDFs from remote shells.
- **Conversations.** Use an OpenAI-compatible profile, switch with `/model`, queue follow-ups or fork from a rewind point. Search Copilot History, export Markdown or turn a workflow into a local skill. AI History also covers local, WSL and SSH sessions from Codex, Claude Code, Kimi Code and OpenCode.
- **Status.** WispTerm checks OSC 7501 reports, agent hooks and screen detection in that order. [Install the Claude Code and Codex hooks](docs/agent-control.md#claude-code-and-codex-integration) with `wisptermctl skill setup`.
- **Passwords.** The Password Store protects its key with Windows DPAPI or macOS Keychain. After explicit approval, `password_input` types a secret into a terminal prompt without putting it into the conversation.
- **Remote access.** The optional [web console and relay](remote/README.md) are disabled by default.

</details>

## Documentation

Watch the Mandarin walkthroughs on Bilibili. [WispTerm practical tips](https://space.bilibili.com/249108235/lists/8423637?type=season) covers everyday terminal tasks, with [exercises by episode](tutorials/tips/). [Bioinformatics for beginners](https://space.bilibili.com/249108235/lists/9810425?type=season) follows a [sample project](tutorials/README.md) across 12 episodes.

[**All guides**](docs/README.md) · [中文教程](https://xuzhougeng.github.io/wispterm/tutorials/) · [Configuration](docs/configuration.md) · [Media](docs/media.md) · [AI profiles](docs/ai-agent.md) · [Magpie](docs/magpie.md) · [SSH forwarding](docs/port-forwarding.md) · [FAQ](docs/faq.md) · [Development](docs/development.md)

## Keyboard shortcuts

| Action | Windows / Linux | macOS |
| --- | --- | --- |
| Open Command Center | Ctrl+Shift+P | Cmd+Shift+P |
| Start a session | Ctrl+Shift+T | Cmd+Shift+T |
| Split right / down | `Ctrl+Shift++` / `Ctrl+Shift+-` | `Cmd+Shift++` / `Cmd+Shift+-` |
| Reopen a closed tab or split | Ctrl+Shift+U | Cmd+Shift+U |
| Toggle Copilot | Ctrl+Shift+A | Cmd+Shift+A |
| Open settings | Ctrl+, | Cmd+, |

<details>
<summary>All shortcuts, custom bindings and SSH latency</summary>

| Action | Windows / Linux | macOS |
| ------ | --------------- | ----- |
| Show/hide Quake drop-down | <kbd>Ctrl+&#96;</kbd> | <kbd>Ctrl+&#96;</kbd> |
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

> On macOS, most shortcuts use **Cmd** for Ctrl and **Opt** for Alt. Quake (<kbd>Ctrl+&#96;</kbd>) and tab switching (**Ctrl+Tab** / **Ctrl+Shift+Tab**) keep Ctrl to avoid conflicts with system shortcuts.

In Command Center, choose **Agent Sessions** to search this window's live agents.
Sessions that need attention appear first. Use ↑/↓ to select a session, Enter to
focus its pane, or Esc to dismiss the list. Hold **Alt** (**Option** on macOS)
to see the tab shortcuts in the sidebar. The hints follow custom digit bindings.

**Undo Close** (`undo_close`) reopens up to 16 recently closed tabs or splits in
this window, newest first. It uses the saved layout and working directories and
starts fresh shells. Running processes and terminal output are lost on close.
If the original split no longer fits its layout, it reopens in a new tab.
The history excludes tmux-managed tabs and clears when the window closes.

</details>

## Usage

<details>
<summary>Command-line options</summary>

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

</details>

<details>
<summary>AI Chat Markdown export</summary>

In an active AI Chat or Agent tab, open the command center with `Ctrl+Shift+P`
and run:

- `Export AI Chat Markdown` to save the full transcript, including thinking,
  tool details, and usage metadata.
- `Export AI Chat Markdown Clean` to save a publishing-friendly Markdown file
  with only the user inputs and the final AI answer.

WispTerm opens a save dialog with a `.md` filename. After saving, the
saved path is copied to the clipboard.

</details>

<details>
<summary>SSH current directory for downloads and uploads</summary>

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

</details>

## Building

Use **Zig 0.17.1**. See the [development guide](docs/development.md) for dependencies, tests and packaging.

<details>
<summary>Windows and macOS build commands</summary>

Windows (PowerShell):

```powershell
zig build                 # Debug build for development
zig build -Doptimize=fast # Optimized build for distribution
```

macOS (building requires macOS 13+ and Zig 0.17.1; the built app also runs on macOS 12, best-effort):

```bash
zig build macos-app -Dtarget=aarch64-macos   # Apple Silicon .app bundle (use x86_64-macos on Intel)
open zig-out/bin/WispTerm.app                  # launch the built app
```

</details>

<details>
<summary>Architecture</summary>

[![WispTerm architecture: native hosts, shared Zig application and terminal core, platform services, and optional web remote](docs/assets/wispterm-architecture.svg)](docs/assets/wispterm-architecture.svg)

WispTerm follows [Ghostty's core/runtime separation](https://github.com/ghostty-org/ghostty/blob/main/src/apprt.zig):
native hosts provide windows and events, while shared Zig code coordinates the
workspace and terminal sessions. **libghostty-vt** provides VT parsing and terminal
state; WispTerm owns the rendering pipeline and workspace features. The optional
Remote console connects through a relay and uses xterm.js in the browser.

See the [architecture and host contract](docs/architecture.md) for module boundaries
and the [Remote guide](remote/README.md) for the web console and relay.

</details>

<details>
<summary>Versions</summary>

The desktop app version is the repository root version in `build.zig.zon`
(currently `1.52.0`) and is what `wispterm --version`, release notes, desktop
packages, and the command center `Version` entry use.

The WispTerm Remote web console/relay under `remote/` has an independent npm/web
version (currently `0.32.0`). Desktop releases do not require a Remote version
bump unless the release explicitly includes changes under `remote/`.

</details>

## Credits

WispTerm builds on [arya-s/phantty](https://github.com/arya-s/phantty), which provided the original Zig and Windows terminal core. It uses [Ghostty](https://github.com/ghostty-org/ghostty) for terminal emulation and [stb_image](https://github.com/nothings/stb) for image decoding.

[MIT license](LICENSE) · [Zenodo](https://doi.org/10.5281/zenodo.20660541)

<details>
<summary>Citation and acknowledgment</summary>

Xu, Z.-G. (2026). *WispTerm* (Version 1.52.0) [Computer software]. Zenodo.
https://doi.org/10.5281/zenodo.20660541

Copyable acknowledgment template:

```text
We used WispTerm as part of our computational environment for life sciences data
analysis, remote computing workflows, reproducible command-line processing, and
the organization of related literature and analysis code.

Xu, Z.-G. (2026). WispTerm (Version 1.52.0) [Computer software]. Zenodo.
https://doi.org/10.5281/zenodo.20660541
```

</details>

<details>
<summary>Star History</summary>

<a href="https://star-history.com/#xuzhougeng/wispterm&Date">
  <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=xuzhougeng/wispterm&type=Date" />
</a>

</details>
