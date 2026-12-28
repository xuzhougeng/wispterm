# Agent Terminal Control API (`wisptermctl`)

WispTerm can expose a small local control API so external agents — Claude
Code, Codex CLI, or your own scripts — can list panes, read terminal output, and
send input to any terminal running inside WispTerm. This lets one agent in pane A
drive a build/test in pane B and read the result, i.e. several agents
collaborating in one workspace.

It is the same low-level capability the built-in Copilot uses internally, opened
through a local door. The built-in Copilot does **not** need `wisptermctl`.

## Installing

`wisptermctl` is released on its own, with its own version: take the zip from
the newest
[`wisptermctl-v…` release](https://github.com/xuzhougeng/wispterm/releases?q=wisptermctl-v&expanded=true),
and put the program for your system in a folder on your `PATH`.
`wisptermctl --version` prints the version. The copies that came with WispTerm
releases (up to `wisptermctl-v1.52.0.zip`) are older than 1.0.0.

## Enabling

Off by default. In your WispTerm config:

```
agent-control-enabled = true
# agent-control-port = 0   # optional; 0 = let the OS pick a free loopback port
```

Restart WispTerm. On start it:

- binds a **127.0.0.1**-only TCP listener (never a public interface), and
- writes a random auth token + the chosen port to
  `<config-dir>/agent-control.json` with `0600` permissions.

`<config-dir>` is `$XDG_CONFIG_HOME/wispterm` (Linux), `~/.config/wispterm`
(Linux fallback), `~/Library/Application Support/wispterm` (macOS), or
`%APPDATA%\wispterm` (Windows). The `wisptermctl` client reads this file to find
and authenticate to the running instance automatically — you never pass a token
or port by hand.

## The `wisptermctl` client

`wisptermctl` is shipped as a **separate** binary (it is not part of the WispTerm
app bundle). Build it with:

```
zig build wisptermctl        # → zig-out/bin/wisptermctl
```

### Claude Code and Codex integration

Put the standalone client in a stable location on your PATH. These four
commands work offline, even before you enable the control API:

```sh
wisptermctl skill print    # inspect the bundled SKILL.md
wisptermctl skill status   # inspect both installations without writing
wisptermctl skill setup    # install or repair missing files and hooks
wisptermctl skill remove   # uninstall this client's hooks and unmodified skills
```

| Agent | Skill | SessionStart and SessionEnd |
| --- | --- | --- |
| Claude Code | `~/.claude/skills/wispterm/SKILL.md` | `~/.claude/settings.json` |
| Codex | `~/.agents/skills/wispterm/SKILL.md` | `~/.codex/hooks.json` |

The home directory is `USERPROFILE` on Windows. An absolute
`CLAUDE_CONFIG_DIR` replaces `~/.claude`; `CODEX_HOME` replaces `~/.codex`,
not the [Codex user skill directory](https://developers.openai.com/codex/skills/).
The installer uses the current executable's absolute path. Run `remove`
before moving it, then run `setup` from the new location. Setup checks both
configurations before writing, merges JSON without replacing unrelated hooks,
and does not touch Codex's `notify`, trust settings or WispTerm's config.
Invalid JSON and conflicting skill files stop setup. Remove leaves edited
skills in place. Status reports file contents, not runtime approval.

1. Enable [local control](#enabling) and restart WispTerm.
2. Start a new local Claude Code or Codex session. Review and trust the
   installed [Codex hooks](https://developers.openai.com/codex/hooks/) in
   `/hooks` and start a new session if needed. Use versions supporting
   [Claude Code session hooks](https://code.claude.com/docs/en/hooks) or
   Codex session hooks, respectively.
3. From another pane, run `wisptermctl panes` and then
   `wisptermctl agent-state -t ID`. For an unambiguous live binding the
   response includes `"agentSession":{"app":"codex","id":"..."}` (or
   `claude_code`). This is independent of badge and OSC 7501 status.

Each native local child gets `WISPTERM_SURFACE_ID` and a fresh
`WISPTERM_LAUNCH_ID` before it starts, not the API token. The hook reads the
agent's JSON on stdin and submits the provider, event and identifiers to
the authenticated loopback API. The start hook also reports the project
directory when supplied by the agent. On success it tells the agent its
own pane ID and how to find the skill. It stays silent outside WispTerm or
when the API is unavailable. No remote installation or forwarding is done.

The live binding clears on a matching session end, a fresh shell prompt
(OSC 133 A), process exit, reconnect or pane close. Conflicting
session starts in one launch suppress the binding until the next prompt or
reconnect. The launch ID prevents accidental cross-instance matches, not
impersonation by other processes in that pane.

### Program Resume

Use a matching version of `wisptermctl`, run `wisptermctl skill setup` and
trust the session hooks as described above. Set both options in WispTerm's
config and restart before starting a local Claude Code or Codex session.

```ini
agent-control-enabled = true
restore-tabs-on-startup = true
```

Quit normally with the agent still open. The last window saves its layout
to `session.json` in the config directory. For each eligible pane the file
contains the provider, exact session UUID and start directory in plain text.
It excludes the launch ID, control token, transcript and agent command line.

On the next ordinary launch WispTerm opens a local shell in the saved directory
and submits `claude --resume <uuid>` or `codex resume <uuid>` in that split.
The CLI must be available on the shell's PATH and have access to the saved
conversation. CLI errors remain visible in the terminal. Background jobs and
running builds end when WispTerm exits.

Missing or conflicting hook data, duplicate bindings, unavailable directories
and unrecognized shell commands leave a regular terminal. WispTerm never picks
the latest conversation from history. SSH, WSL, workspace recipes and Undo
Close do not trigger Claude Code or Codex resume. Launch with
`--working-directory` to skip startup restore once.

### Run a job and collect its exit code

```sh
wisptermctl run --label tests --split=below -- zig build test
wisptermctl wait tests
echo "$?"
```

`run` starts the executable directly, with the remaining arguments preserved.
Use an explicit shell for redirection or pipelines. For example,
`wisptermctl run --label demo -- /bin/sh -c 'exit 37'` followed by
`wisptermctl wait demo` returns 37. The wait tracks the pane's child process.
A command typed inside a long-lived shell does not end that shell.

All `-t` flags take either a surface id or a case-sensitive label. Assign a
label to a new job with `run` or `spawn`, or name an existing pane with
`wisptermctl label -t "$id" tests`. Labels start with a letter or digit and
use 1–64 ASCII letters, digits, dots, underscores or hyphens. The 16-digit
hexadecimal surface-id namespace is reserved. Duplicates fail before launch.
Labels belong to this WispTerm process. Closing a pane frees its label, and
the last 64 closed panes retain their results for late waiters. A reused label
selects the current pane. Keep the returned `surfaceId` to target an older job.

### How long a pane lives

A pane opened with `run` or `spawn` is an ordinary pane. It stays open, with its
output, after its command exits, until you close it or run
`wisptermctl close -t tests`.

Nothing keeps running once WispTerm exits. With `restore-tabs-on-startup = true`
the tabs and splits come back in the same directories, but as fresh shells: the
command given to `run` or `spawn` is not started again, and labels and output
are gone. There are two exceptions: Claude Code and Codex sessions, see
[Program Resume](#program-resume), and commands started with `--persist`, below.
For a job that has to outlive WispTerm, start it inside tmux or as a service.

### Start a command again after a restart

```sh
wisptermctl run --persist --label server --cwd ~/site -- npm run dev
```

With `--persist`, for `run` or for `spawn` with a command, WispTerm starts the
command again the next time it opens, in the same place in the layout, in the
directory it was first started in and under the same label. That is a new run
from the beginning, without the earlier output. It happens at every restart
until you close the pane, also when the command had already ended. So do not use
it for a command that must not be repeated, such as a deployment or a deletion.

- `restore-tabs-on-startup = true` is required. Without it the request is
  refused and nothing is started.
- Local control has to be on at the next launch as well. If it is off, or if the
  directory no longer exists, the pane comes back as a shell and the command is
  forgotten.
- The layout is saved when the last window closes normally, and only that
  window's. A command does not come back after a crash or a forced quit, nor
  when its window was closed before another one.
- The command line is saved in `session.json` as plain text, in a file only you
  can read on macOS and Linux. Keep passwords and tokens out of it.
- Workspace recipes and Undo Close never start a command.
- `--persist` cannot be combined with `--kind`: Program Resume continues an
  agent's conversation, where this would begin a new one.
- `wisptermctl panes` shows `"persist":true` on these panes.
- WispTerm 1.52.0 and earlier run the command once and `wisptermctl` warns that
  it will not be started again.

### Watch activity

Start `wisptermctl events --json` in a separate terminal before starting a job.
It opens one authenticated subscription. The initial `ready` line means that
the stream is live. Later lines carry `seq`, `type` and `payload`. For example,

```json
{"seq":42,"type":"process_exited","payload":{"id":"0000000000000003","label":"tests","exitCode":37}}
```

Events include `tab_opened`, `tab_closed`, `pane_opened`, `pane_closed`,
`pane_labeled`, `process_started` (reconnect), `process_exited` and
`agent_state_changed`. Each reader has its own cursor over the latest 256
events. An `overflow` event gives the number dropped. Refresh `panes` to
resynchronize after a gap. Up to 16 clients can subscribe at once. The stream
omits terminal contents, command lines, program messages and authentication
tokens.

### Program status over OSC 7501

WispTerm uses libghostty-vt's parser for the
[Program Status Protocol](https://www.superlogical.com/rex/docs/build/program-status).
Try these in a POSIX shell inside WispTerm.

```sh
printf '\033]7501;state=working:app=build:progress=40\007'
printf '\033]7501;state=blocked:id=test:kind=permission:msg=QWNjZXB0Pw==\033\\'
printf '\033]7501;state=clear\007'
```

Shell integration can clear transient reports at the very next prompt. For
a lasting example, send the reports from a program that stays running.
The terminal accepts BEL or ST and answers a capability query with the same
terminator. It never echoes report text. Each pane keeps up to 64 records,
evicting the least recently updated. Updating an id replaces its record.
Children inherit the nearest ancestor's `app`. Clearing an id removes its
subtree, and clearing the root removes all records. A new shell prompt
(OSC 133 A) or PTY exit removes transient records. Done and error survive.
A full reset (RIS) clears the records. Alternate-screen switches and soft
resets leave them intact.

| Report | WispTerm state |
| --- | --- |
| `blocked` with `kind=permission` | `waiting_approval` |
| Other `blocked`, including question or auth | `needs_input` |
| `error` | `failed` |
| `working` | `running` |
| `done` | `done` |
| `idle` | `idle` |

The table is ordered by badge priority. Ties favor the most recent update.
`agent-state` includes the selected record as `programStatus`, with its
`id`, inherited `app`, original `state`, `kind`, `progress` and decoded
`title` and `msg`. Unrecognized programs use the generic `program` badge.
These fields are untrusted program output. Never treat them as authorization
to perform an action or as a command to execute.

### Commands

```
wisptermctl panes
    List tabs/panes as JSON: surface id, title, cwd, cols/rows, cursor,
    focus, agent detection, and split geometry.

wisptermctl get-text -t <target> [--recent N]
    Print a surface's terminal text. Without --recent you get a recent window
    (~1000 rows); --recent N prepends up to N scrollback rows.

wisptermctl send-text -t <target> [--submit] "<text>"
    --submit appends Enter to the same queued write.
    Send input to a surface. C-style escapes are decoded: \n \r \t \0 \\ \xNN.
    To run a command, include a trailing newline, e.g. "cargo test\n".

wisptermctl send-keys -t <target> <key>...
    Press named keys in order. Each key is encoded the way a keypress in that
    pane would be — honoring the Kitty keyboard protocol and application
    cursor-key mode the foreground program enabled — so `shift+enter` reaches
    Claude Code as "insert newline" and `up` reaches a TUI in the form it
    expects. Key names (case-insensitive, herdr's grammar): a single
    character (`a`, `/`, `你`); `enter`, `tab`, `esc`, `backspace`, `space`,
    `delete`, `insert`, `home`, `end`, `pageup`, `pagedown`, `up`, `down`,
    `left`, `right`, `f1`..`f12`; named punctuation (`minus`, `plus`,
    `backtick`, `comma`, `period`, `slash`, ...); and chords joined with `+`:
    `ctrl+c`, `alt+x`, `shift+tab`, `ctrl+shift+s`. Legacy `C-c` / `M-x`
    are accepted. All keys go out as one write. An unknown name exits 2
    before anything is sent.

wisptermctl wait-for -t <target> "<pattern>" [--regex] [--lines N] [--timeout SECONDS]
    Poll get-text until the output contains <pattern> (default 60s). With
    --regex the pattern is matched against each line (the same regex dialect
    the agent detection manifests use); --lines N searches only the last N
    lines so old output cannot satisfy the wait. Exit 0 on match, 2 on timeout.

wisptermctl label -t <target> NAME
    Assign or change a pane label.

wisptermctl run [--label NAME] [--cwd DIR] [--split right|below] -- program args...
    Start a child in a new tab or split and print its surfaceId as JSON.

wisptermctl wait TARGET [--timeout SECONDS]
    Return the child exit code. No timeout by default. Exit 2 on timeout
    without stopping the job. A missing or unknown status exits 1 with a
    diagnostic. Check stderr to distinguish errors from child exits 1 or 2.

wisptermctl close -t <target>
    Close one pane and return once it is gone. Whatever runs in it ends with
    it, and no confirmation is shown. Focus stays where it is unless the pane
    had it, and closing the only pane of a tab closes the tab. The last pane of
    a window is left open and the command exits 1. Undo Close brings back the
    pane, not the program. `wait` on a job closed while running exits 1. Needs
    a WispTerm later than 1.52.0; earlier ones answer `invalid request`.

wisptermctl events --json
    Stream activity until disconnected.

wisptermctl spawn [--label NAME] [--cwd DIR] [--kind AGENT] [--split right|down] [--wait-ready]
                  [--timeout SECONDS] [-- program args...]
    Open a NEW tab (no separate window), or with --split a new pane next to
    the active tab's focused one, and print {"surfaceId":"..."} once the UI
    thread has created it. --cwd sets the working directory (default: the
    active tab's cwd). Everything after `--` is the command to run (default:
    your configured shell). --kind names a supported agent (claude, codex,
    gemini, copilot, cursor, kimi, opencode, pi, qwen, grok, ...): its
    launcher is run with the args after `--` and the pane is tagged with that
    identity for screen detection. --wait-ready (needs --kind) blocks until
    the agent is at its prompt; if it stopped on a decision first (a trust
    or permission dialog) the id is still printed and the exit code is 5
    (agent_not_ready). Default --timeout for --wait-ready is 30s.

wisptermctl agent-state -t <target>
    Print the surface's agent and lifecycle state as JSON: agentApp,
    agentState (idle | running | waiting_approval | needs_input | done |
    halted | failed | none), agentBadge, agentConfidence. OSC 7501 takes
    priority, followed by the OSC 7748 hook and finally screen detection.

wisptermctl wait-agent -t <target> [--until STATE]... [--timeout SECONDS]
    Wait until the agent's state is one of the --until values and print it.
    Default: ready (idle, done, waiting_approval, needs_input). STATE accepts
    the state names plus ready, blocked (waiting_approval + needs_input) and
    run. Returns at once when the state already matches. Exit 0, or 2 on
    timeout (default 60s).

wisptermctl prompt -t <target> "<text>" [--submit] [--wait] [--until STATE]... [--timeout SECONDS]
    Submit text and Enter in one queued write (--submit is implicit). If the
    agent is already waiting for a decision nothing is sent and the exit code
    is 3 (agent_blocked): read the screen and answer it with send-text first.
    With --wait, the command then waits like wait-agent (default: ready). If
    the agent was not already working and no working or blocked state appears
    within 5s, the exit code is 4 (prompt_stalled); read the agent before
    retrying so the prompt is not submitted twice. Escapes are decoded as in
    send-text; keep the prompt to one line.
```

Surface ids come from `wisptermctl panes` (the `id` field). Except for
`wait`, commands use 0 for success,
1 request failed / surface gone, 2 timeout, 3 agent_blocked, 4 prompt_stalled,
5 agent_not_ready, 6 for a wait that lost [contact](#when-the-connection-drops)
with another device.

### Example: start a helper agent, hand it work, wait for it

```sh
pane=$(wisptermctl spawn --kind codex --split right --wait-ready -- -m gpt-5.4 | jq -r .surfaceId)
wisptermctl prompt -t "$pane" "Review the current diff" --wait --timeout 300
wisptermctl get-text -t "$pane" --recent 120
wisptermctl close -t "$pane"               # when you are done with it
```

### Example: wait for the agent to need you, look, then answer

```sh
wisptermctl wait-agent -t "$pane" --until blocked --timeout 120
wisptermctl get-text -t "$pane"
wisptermctl send-text -t "$pane" "1\r"     # pick option 1
wisptermctl send-keys -t "$pane" esc        # or cancel the dialog
```

### Example: jump to a saved session in its own tab

```sh
wisptermctl spawn --cwd "F:\1_Bio-analysis" -- claude -r 1b42b2ea   # the issue's use case
wisptermctl spawn --cwd /home/me/code                              # just a shell in that dir
wisptermctl spawn                                                  # new tab, active tab's cwd
```

### Example: run a test in another pane and read the result

```sh
id=$(wisptermctl panes | jq -r '.tabs[0].surfaces[0].id')
wisptermctl send-text -t "$id" "cargo test\n"
wisptermctl wait-for  -t "$id" "test result:" --timeout 120
wisptermctl get-text  -t "$id" --recent 200
```

## Control another device

`--remote <device>` runs a command in a WispTerm on another computer instead of
this one. An agent on your laptop can use the SSH sessions, build machines and
private networks that your workstation is already connected to.

```sh
wisptermctl remotes                                   # the devices paired here
wisptermctl --remote ws-a panes
wisptermctl --remote ws-a run --label tests -- zig build test
wisptermctl --remote ws-a wait tests
wisptermctl --remote ws-a get-text -t tests
```

The controlled computer runs WispTerm on Windows or macOS. The one you work from
needs only `wisptermctl`, on any system: it connects by itself, and
`agent-control-enabled` is not used. Both connect out to a
[WispTerm Remote relay](../remote/README.md), so neither needs an open port. The relay must be a version with device control.
Requests and replies are encrypted end to end with a key only the two devices
hold, so the relay cannot read or forge them. See the
[protocol](protocols/device-control.md).

### Set it up

On the computer to be controlled:

```sh
wisptermctl host enable --relay https://remote.example.com --access read   # or write
wisptermctl pair laptop          # the pairing code goes to the clipboard
```

On the computer you will work from, with the code on its clipboard:

```sh
wisptermctl add ws-a --clipboard
wisptermctl --remote ws-a panes
```

If the relay has a [relay key](../remote/README.md#keep-others-off-your-relay),
copy it to the clipboard and add `--relay-key clipboard` to `host enable`
(`stdin` reads it from standard input). It is not taken as an argument, so it
stays out of your shell history. The pairing code hands it on, so the other
computer needs nothing more. This takes a WispTerm later than 1.52.0 on the
computer to be controlled, and `wisptermctl` 1.1.0 or later on both. When the
relay gets a new key, enable and pair (`pair NAME --replace`) again.

The code works like a password: whoever has it can control the computer it came
from. `pair --print` shows it instead of copying it, and `add` without
`--clipboard` reads it from standard input.

`host enable` edits the WispTerm config: `remote-enabled`, `remote-server-url`,
`agent-control-remote`, `remote-relay-key` if you give one and, if there is
none, a random `remote-session-key`. A new relay address drops the old relay's
key.
Restart WispTerm when it says so, which is after the first time or a new relay.
For a portable install, put `wisptermctl` next to `wispterm.conf` or name that
file with `--config`.

| Command | |
| --- | --- |
| `host status` | Whether this computer can be controlled, by whom, and what is missing |
| `host enable --access read` | Change the access. Applies without a restart |
| `host enable --relay-key none` | Forget the relay key |
| `host disable` | Let nobody in. Applies without a restart and keeps the pairings |
| `unpair NAME` | Remove a pairing, on either computer. On the controlled one it also ends an open session |

Both sides can also be paired in WispTerm: **Pair Controlling Device** and **Add
Remote Device** in the command center, and **Settings → Remote** to remove one.

`wisptermctl` connects to the relay directly and does not use a proxy.

### What a paired device can do

| Access | Commands |
| --- | --- |
| `read` | `panes`, `get-text`, `ui-state`, `agent-state`, `wait-for`, `wait-agent`, `wait` |
| `write` | The above, plus `send-text`, `send-keys`, `prompt`, `run`, `spawn`, `close`, `label` |

**`write` is as powerful as sitting at the computer.** The device can start
programs and type into any open terminal, including shells logged in to other
servers. The lower of `agent-control-remote` and the device's own grant applies.

The title bar says who is in control, up to 30 seconds after their last command.
Up to 16 commands from other devices can run at once. Sessions and
commands that change something are recorded in
`<config-dir>/agent-control-remote.log`, without the text that was typed.

### When the connection drops

Panes belong to the WispTerm on the controlled computer. If the controlling
computer loses its network, sleeps or is switched off, whatever runs in them goes
on. Come back later and use the same label, without pairing again:

```sh
wisptermctl --remote ws-a run --label build -- zig build
# hours later, after any number of disconnects
wisptermctl --remote ws-a wait build
wisptermctl --remote ws-a get-text -t build --recent 200
```

`--persist` is not needed for this: it is for a restart of WispTerm on the
controlled computer. That WispTerm has to stay open and its computer awake.

A wait that is running when the connection drops (`wait`, `wait-for`,
`wait-agent`, and the waiting part of `prompt --wait` and `spawn --wait-ready`)
says so on stderr, reconnects by itself and goes on. This needs a `wisptermctl`
later than 1.1.0; earlier ones exit 1. The time without a
connection counts towards `--timeout`. A `wait` without a timeout keeps trying.

It exits **6** when the outcome is not known:

- the device could not be reached when the wait began, or still could not when
  its timeout ran out;
- the device or the relay refuses the connection, for example after `unpair` or a
  new relay key;
- WispTerm was restarted there meanwhile, so the pane is gone.

`wait` otherwise returns the job's own exit code, which can also be 6: the message
on stderr tells them apart.

If the controlled computer runs WispTerm 1.52.0 or earlier, only a wait on a
**label** reconnects. One on a surface id exits 6 at once, because there is no
telling whether the id still means the same pane.

Commands that do something (`run`, `send-text`, `prompt` and so on) are never
repeated.

### Differences from local use

- Surface ids and labels are those of the other device. `events`, `skill` and
  the commands above work on this computer only.
- `run` and `spawn` quote arguments for the OS `wisptermctl` runs on. Keep them
  plain when the other device runs a different OS.
- A command other than a wait that got no answer in time exits 2, and one whose
  link dropped exits 1. Either may have run, and is not sent again.

## Security

- Listener is bound to `127.0.0.1` only — not reachable off the machine.
- Every request must carry the token from the `0600` discovery file; the token
  is compared in constant time. A wrong/absent token is rejected as
  `unauthorized`.
- The API is disabled unless you opt in with `agent-control-enabled = true`.
- Other computers get in only through [pairing](#control-another-device), and
  only while `agent-control-remote` is `read` or `write`. It is `off` by default.
  It works without the local API, so check both settings.

## Cross-platform notes

Works on Linux, macOS, and Windows. Reads/writes pin the target surface through
the same process-wide liveness guard the built-in agent uses, so they are safe
from any thread without relying on the Win32 message bus (which does not exist on
Linux/SDL).

## Limitations

- Job status and labels expire when WispTerm exits.
- Each request must fit in 64 KiB after JSON encoding, including the token
  and final newline. The CLI rejects oversized input before sending any text.
- On macOS and Linux, `run` and `spawn` accept up to 64 arguments including
  the executable. They share 1,024 bytes including one NUL per argument.
- `send-keys` covers the keys listed above; anything else (e.g. `f13`, a
  super/cmd chord) still needs raw `\xNN` escapes in `send-text`.
- Except for `events`, each connection handles one request. Text waits poll
  every 500 ms. Exit and agent waits poll every 100 ms.
- `prompt` sends the text as typed input without bracketed-paste markers, so
  a multi-line prompt would submit at its first newline.
- Without a live OSC 7501 record or hook marker, agent state follows
  screen detection, so an agent WispTerm cannot identify (see
  [KNOWN_ISSUES.md](../KNOWN_ISSUES.md)) reports `none` and `wait-agent`
  times out. `spawn --kind` tags the pane itself, so agents started that way
  are always identified.
- Full-screen agents (Claude Code, OpenCode) draw their conversation on the
  alternate screen; `get-text` returns the visible screen plus the main
  screen's scrollback, not the agent's earlier replies.
