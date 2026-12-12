"""Exercise the real CLI, control server and child PTYs without key injection."""
import json
import os
import select
import shlex
import subprocess
import sys
import time
from pathlib import Path

import pytest

from .conftest import APP_BUNDLE, CTL_BINARY, LINUX_BINARY, require_linux_gui
from .driver.panes import primary_pane_id
from .driver.wait import wait_until

pytestmark = pytest.mark.e2e


@pytest.fixture
def isolated_ctl():
    if sys.platform == "darwin":
        pytest.importorskip("Quartz")
        if not Path(APP_BUNDLE).is_dir() or not Path(CTL_BINARY).is_file():
            pytest.skip("build macos-app and wisptermctl first")
        from .driver.macos import MacDriver
        driver = MacDriver(APP_BUNDLE, CTL_BINARY)
        with driver.visual_window():
            yield driver.ctl
    elif sys.platform == "linux":
        require_linux_gui()
        from .driver.linux import LinuxDriver
        driver = LinuxDriver(binary=LINUX_BINARY, ctl_binary=CTL_BINARY)
        try:
            driver.launch()
            yield driver.ctl
        finally:
            driver.quit()
    else:
        pytest.skip("requires a POSIX PTY")


def test_skill_hooks_bind_only_the_launching_pane(isolated_ctl):
    ctl = isolated_ctl
    env = ctl._env()
    home = Path(ctl.home)
    env.update(CODEX_HOME=str(home / ".codex"), CLAUDE_CONFIG_DIR=str(home / ".claude"))
    for name in ("WISPTERM_SURFACE_ID", "WISPTERM_LAUNCH_ID"):
        env.pop(name, None)

    def skill(action):
        return subprocess.run([ctl.binary, "skill", action], env=env, check=True,
                              text=True, capture_output=True, timeout=5).stdout

    def session(pane):
        return json.loads(ctl._run(["agent-state", "-t", pane])).get("agentSession")

    assert skill("setup") == skill("status") == skill("setup")
    original = primary_pane_id(ctl.panes())
    children = {}
    for provider, settings, skill_root in (
        ("claude_code", ".claude/settings.json", ".claude"),
        ("codex", ".codex/hooks.json", ".agents"),
    ):
        assert (home / skill_root / "skills/wispterm/SKILL.md").read_text() == skill("print")
        hooks = json.loads((home / settings).read_text())["hooks"]
        start = hooks["SessionStart"][0]["hooks"][0]["command"]
        end = hooks["SessionEnd"][0]["hooks"][0]["command"]
        sid = f"session-{provider}"
        payload = json.dumps({"hook_event_name": "SessionStart", "session_id": sid})
        outside = subprocess.run(["/bin/sh", "-c", start], input=payload, env=env, check=True,
                                 text=True, capture_output=True, timeout=5)
        assert not outside.stdout and not outside.stderr
        script = (
            f"printf %s {shlex.quote(payload)} | {start}; "
            'printf "\ncontext-done\n"; read -r answer; '
            f"printf %s {shlex.quote(payload.replace('SessionStart', 'SessionEnd'))} | {end}; "
            'printf "\nend-done\n"; read -r answer'
        )
        pane = json.loads(ctl._run(["run", "--", "/bin/sh", "-c", script]))["surfaceId"]
        ctl.wait_for(pane, "context-done")
        output = ctl.get_text(pane)
        assert pane in output and "additionalContext" in output and sid not in output
        children[pane] = {"app": provider, "id": sid}
    assert session(original) is None
    for pane, expected in children.items():
        assert session(pane) == expected
        ctl._run(["send-text", "-t", pane, "--submit", "end"])
        ctl.wait_for(pane, "end-done")
        assert session(pane) is None
    assert skill("remove") == skill("remove")


@pytest.mark.skipif(sys.platform != "darwin", reason="uses macOS application termination")
@pytest.mark.parametrize("shell_path,profile", [("/bin/sh", ".profile"), ("/bin/zsh", ".zshrc")])
def test_program_resume_across_normal_quit(tmp_path, shell_path, profile):
    """Exercise real hooks, shutdown and fresh PTYs without invoking a user's agents."""
    AppKit = pytest.importorskip("AppKit")
    if not Path(APP_BUNDLE).is_dir() or not Path(CTL_BINARY).is_file():
        pytest.skip("build macos-app and wisptermctl first")
    from .driver.macos import MacDriver

    settings = "restore-tabs-on-startup = true\nconfirm-close-running-program = false\n"
    cases = [
        ("codex", "019abcde-1234-7456-a890-123456789abc", "codex", "resume"),
        ("claude_code", "cbcc39a0-2005-44c4-9f2c-c22f3e6e3aca", "claude", "--resume"),
    ]

    def split_panes(ctl):
        # Node storage order can change when rebuilding the tree.
        panes = ctl.panes()["tabs"][0]["surfaces"]
        if len(panes) == 2:
            return sorted(panes, key=lambda pane: pane["x"])

    driver = MacDriver(APP_BUNDLE, CTL_BINARY)
    with driver.visual_window(extra_config=settings):
        ctl = driver.ctl
        ctl.spawn(split="right")
        panes = wait_until(lambda: split_panes(ctl), timeout=5)
        focus = [pane["focused"] for pane in panes]
        for pane, (agent, sid, exe, _) in zip(panes, cases):
            cwd = tmp_path / f"{exe} project"
            cwd.mkdir()
            payload = json.dumps(dict(hook_event_name="SessionStart", session_id=sid, cwd=str(cwd)))
            script = (f"printf %s {shlex.quote(payload)} | {shlex.quote(CTL_BINARY)} "
                      f"skill hook {agent}; read -r answer")
            ctl._run(["send-text", "-t", pane["id"], "--submit", script])

            def bound():
                return json.loads(ctl._run(["agent-state", "-t", pane["id"]])).get("agentSession")

            assert wait_until(bound, timeout=5) == {"app": agent, "id": sid}

        app = AppKit.NSRunningApplication.runningApplicationWithProcessIdentifier_(driver.pid)
        assert app and app.terminate()
        path = Path(driver._config_dir()) / "session.json"
        wait_until(path.exists, timeout=10)
        snapshot = path.read_bytes()
        split = json.loads(snapshot)["tabs"][0]["tree"]["split"]
        for side, (agent, sid, exe, _) in zip(("left", "right"), cases):
            shell = split[side]["leaf"]["surface"]["local_shell"]
            assert shell["program"] == {"agent": agent, "session_id": sid}
            assert shell["cwd"] == str(tmp_path / f"{exe} project")
            assert not shell.get("command")

    # A separate HOME rules out reusing the first process's in-memory state.
    driver = MacDriver(APP_BUNDLE, CTL_BINARY)
    home = Path(driver.home)
    config = Path(driver._config_dir())
    config.mkdir(parents=True)
    (config / "session.json").write_bytes(snapshot)
    (home / profile).write_text('export PATH="$HOME:/usr/bin:/bin"\n')
    for _, _, exe, _ in cases:
        stub = home / exe
        stub.write_text('#!/bin/sh\nprintf "started %s %s\\n" "$1" "$2" > "$PWD/resumed"\n'
                        'printf "stub-%s\\n" "$2"\n')
        stub.chmod(0o755)
    with driver.visual_window(extra_config=settings + f"shell = {shell_path}\nenv = PATH={home}:/usr/bin:/bin\n"):
        panes = wait_until(lambda: split_panes(driver.ctl), timeout=5)
        assert [pane["focused"] for pane in panes] == focus
        for pane, (_, sid, exe, verb) in zip(panes, cases):
            marker = tmp_path / f"{exe} project" / "resumed"
            wait_until(marker.exists, timeout=5)
            assert marker.read_text() == f"started {verb} {sid}\n"
            driver.ctl.wait_for(pane["id"], f"stub-{sid}")


def event_lines(proc):
    pending = b""
    while True:
        if b"\n" not in pending:
            assert select.select([proc.stdout], [], [], 8)[0], "event stream stalled"
            block = os.read(proc.stdout.fileno(), 4096)
            assert block, "event stream closed"
            pending += block
            continue
        line, pending = pending.split(b"\n", 1)
        yield json.loads(line)


def test_labeled_child_status_events_submit_and_wait(isolated_ctl):
    ctl = isolated_ctl

    def invoke(*args, expected=0):
        result = subprocess.run([ctl.binary, *args], env=ctl._env(), capture_output=True,
                                text=True, timeout=10)
        assert result.returncode == expected, (args, result.returncode, result.stderr)
        return result.stdout

    sub = subprocess.Popen([ctl.binary, "events", "--json"], env=ctl._env(), stdout=subprocess.PIPE)
    try:
        events = event_lines(sub)
        assert next(events)["type"] == "ready"
        first = primary_pane_id(ctl.panes())
        invoke("label", "-t", first, "initial")
        invoke("send-text", "-t", "initial", "--submit", "echo ready-$((20+22))")
        invoke("wait-for", "-t", "initial", "ready-42", "--timeout", "5")
        invoke("send-text", "-t", "initial", "echo keys-$((7*7))")
        invoke("send-keys", "-t", "initial", "enter")
        invoke("wait-for", "-t", "initial", "keys-49", "--timeout", "5")
        assert "keys-49" in invoke("get-text", "-t", first)

        script = (
            r"printf '\033]7501;state=working:app=codex\007'; "
            r"printf '\033]7501;state=blocked:id=build:kind=permission:msg=QWNjZXB0Pw==\033\\'; "
            'IFS= read -r answer; [ "$answer" = "yes" ] || exit 9; '
            r"printf '\033]7501;state=clear\007\033]7501;state=done:app=codex\007'; exit 37"
        )
        result = invoke("run", "--label", "tests", "--split=below", "--", "/bin/sh", "-c", script)
        pane = json.loads(result)["surfaceId"]
        snapshot = json.loads(invoke("wait-agent", "-t", "tests", "--until", "blocked", "--timeout", "5"))
        assert snapshot["id"] == pane
        assert snapshot["agentApp"] == "codex"
        assert snapshot["agentState"] == "waiting_approval"
        assert snapshot["programStatus"]["msg"] == "Accept?"
        assert snapshot["programStatus"]["kind"] == "permission"
        invoke("prompt", "-t", "tests", "no", expected=3)
        invoke("run", "--label", "tests", "--", "false", expected=1)
        invoke("wait", "tests", "--timeout", "0", expected=2)
        invoke("send-text", "-t", "tests", "yes", "--submit")
        invoke("wait", "tests", "--timeout", "5", expected=37)
        assert json.loads(invoke("agent-state", "-t", pane))["agentState"] == "done"

        def listed():
            return next((s for t in ctl.panes()["tabs"] for s in t["surfaces"]
                         if s.get("label") == "tests" and s["id"] == pane), None)

        assert wait_until(listed, timeout=5)["y"] > 0
        child = 'IFS= read -r msg; [ "${#msg}" = 700 ] || exit 8; exit 0'
        second = json.loads(invoke("run", "--label", "other", "--", "/bin/sh", "-c", child))["surfaceId"]
        invoke("prompt", "-t", "other", "a" * 700, "--submit")
        invoke("wait", second, "--timeout", "5")
        seen = []
        deadline = time.monotonic() + 8
        for event in events:
            assert time.monotonic() < deadline
            seen.append(event)
            if event["type"] == "process_exited" and event["payload"].get("id") == second:
                break
        assert any(e["type"] == "tab_opened" and e["payload"].get("id") == second for e in seen)
        assert any(e["type"] == "process_exited" and e["payload"].get("exitCode") == 37 for e in seen)
        states = [e["payload"]["agentState"] for e in seen
                  if e["type"] == "agent_state_changed" and e["payload"]["id"] == pane]
        assert "running" in states and "waiting_approval" in states and "done" in states
        assert all(e["payload"].get("label") == "tests" for e in seen if e["payload"].get("id") == pane)
        assert [e["seq"] for e in seen] == list(range(seen[0]["seq"], seen[-1]["seq"] + 1))

        # The job can exit before the UI even returns its spawn ticket.
        quick = json.loads(invoke("run", "--label=quick", "--", "/bin/sh", "-c", "exit 23"))
        invoke("wait", "quick", "--timeout", "5", expected=23)
        early = next(e for e in events if e["type"] == "process_exited" and
                     e["payload"].get("id") == quick["surfaceId"])
        assert early["payload"]["label"] == "quick"
    finally:
        sub.terminate()
        sub.wait(timeout=5)
