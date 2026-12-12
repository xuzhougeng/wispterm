"""Real Metal window smoke test. Run with make test-macos-visual."""
import io
from pathlib import Path
import platform
import subprocess
import sys
import time

from PIL import Image

from tools.kitty_graphics import emit_png
from .driver import wait
from .driver.panes import primary_pane_id
from .visual_report import Report, changed_fraction, color_coverage, distance, load_rgb

ROOT = Path(__file__).resolve().parents[2]
BIN = ROOT / "zig-out" / "bin"
# Ratios of the entire 100 x 30 window, excluding traffic lights and shadows.
LEFT = (0.15, 0.22, 0.40, 0.39)
RIGHT = (0.61, 0.22, 0.86, 0.39)
TEAL = (32, 182, 158)
CORAL = (231, 103, 79)
BLUE = (58, 136, 255)
GOLD = (250, 193, 67)
# Default unfocused-split-opacity blends 70% tile with 30% theme background.
DIM_CORAL = tuple(round(0.7 * c + 0.3 * bg) for c, bg in zip(CORAL, (31, 36, 48)))
CLEAR = "\033[?25l\033[0m\033[2J\033[H"


def tile(color):
    bg = "\033[48;2;%d;%d;%dm" % color
    return "".join(f"\033[{row};6H{bg}{' ' * 30}\033[0m" for row in range(6, 13))


def kitty_tile():
    # Two distinct halves also catch a stale texture, skew or channel swap.
    image = Image.new("RGB", (120, 60), GOLD)
    image.paste(BLUE, (60, 0, 120, 60))
    png, vt = io.BytesIO(), io.StringIO()
    image.save(png, "PNG")
    emit_png(png.getvalue(), cols=30, rows=7, move_cursor=False, image_id=42,
             wispterm_fallback=False, stream=vt)
    # Suppress protocol replies to the shell.
    return "\033[6;6H" + vt.getvalue().replace("_Ga=T", "_Gq=2,a=T", 1)


def draw(app, pane, marker, stamp, body):
    # A file keeps binary escape sequences out of shell parsing and the
    # marker out of terminal echo. A match confirms the PTY consumed the frame.
    badge = "\033[48;2;%d;%d;%dm   \033[0m" % stamp
    payload = CLEAR + body + f"\033[3;6H{badge}  \033[1m{marker}\033[0m\033[24;1H"
    Path(app.home, "visual.vt").write_text(payload, encoding="utf-8")
    app.send_text('cat "$HOME/visual.vt"\n', pane)
    app.wait_for(pane, marker, timeout=6)


def stamp_visible(image, color, right):
    # Three cells beside the step label, outside every measurement region.
    # Allow for titlebar and split padding differences across display scales.
    x = 0.58 if right else 0.125
    region = image.crop((round(x * image.width), round(0.09 * image.height),
                         round((x + 0.055) * image.width), round(0.16 * image.height)))
    return color_coverage(region, color) >= 0.10


def capture(app, window_id, report, name, stamp=None, *, right=False):
    """Wait for presentation after the control channel acknowledges the VT."""
    path = Path(app.home, "capture.png")
    deadline = time.monotonic() + 5
    previous = None
    while True:
        path.unlink(missing_ok=True)
        app.capture_window(window_id, str(path))
        current = load_rgb(path)
        # A stable shell echo may precede the actual frame even after the
        # control channel sees its text. Require this step's badge in both.
        visible = stamp is None or stamp_visible(current, stamp, right)
        if visible and previous is not None and changed_fraction(distance(previous, current)) < 0.001:
            report.frame(name, current)
            return
        if time.monotonic() >= deadline:
            report.frame(name, current)
            reason = "window did not settle" if visible else "frame marker did not appear"
            raise RuntimeError(f"{reason} for {name}")
        previous = current if visible else None
        time.sleep(0.12)


def new_pane(app, split=None):
    before = app.ctl.panes()
    known = {s["id"] for t in before["tabs"] for s in t["surfaces"]}
    app.ctl.spawn(split=split)

    def ready():
        panes = app.ctl.panes()
        if len(panes["tabs"]) != len(before["tabs"]) + (0 if split else 1):
            return None
        if split and panes["activeTab"] != before["activeTab"]:
            return None
        active = primary_pane_id(panes)
        if active in known:
            return None
        surface = next(s for t in panes["tabs"] for s in t["surfaces"] if s["id"] == active)
        if split == "right" and surface["x"] < 0.45:
            return None
        return active

    return wait.wait_until(ready, timeout=6)


def exercise(app, window_id, report):
    def shot(pane, name, label, stamp, body="", *, right=False):
        draw(app, pane, label, stamp, body)
        capture(app, window_id, report, name, stamp, right=right)

    layout = app.ctl.panes()
    pane = primary_pane_id(layout)
    surface = next(s for t in layout["tabs"] for s in t["surfaces"] if s["id"] == pane)
    grid = (surface["cols"], surface["rows"])
    if grid != (100, 30):
        capture(app, window_id, report, "unexpected-grid")
        raise RuntimeError(f"expected a 100 × 30 grid, got {grid[0]} × {grid[1]}")
    shot(pane, "ready", "01   /   Ready", (168, 144, 247))
    shot(pane, "terminal", "02   /   True color", TEAL, tile(TEAL) +
         "\033[16;6HWispTerm    Aa Bb Cc   0123456789" +
         "\033[18;6H终端渲染    中文测试    全角字符")
    report.check("VT true color", "ready", "terminal", LEFT, (0.90, 1), color=TEAL, coverage=0.90)
    report.check("Latin text", "ready", "terminal", (0.135, 0.505, 0.445, 0.54), (0.025, 0.5))
    report.check("CJK text", "ready", "terminal", (0.135, 0.566, 0.445, 0.605), (0.025, 0.5))

    shot(pane, "erased", "03   /   Erase", (230, 144, 192))
    report.check("Erase restores background", "ready", "erased", (0.115, 0.18, 0.94, 0.86), (0, 0.001))

    shot(pane, "kitty", "04   /   Kitty PNG", GOLD, kitty_tile())
    report.check("Kitty PNG · left", "erased", "kitty", (0.15, 0.22, 0.26, 0.39),
                 (0.9, 1), color=GOLD, coverage=0.90)
    report.check("Kitty PNG · right", "erased", "kitty", (0.29, 0.22, 0.4, 0.39),
                 (0.9, 1), color=BLUE, coverage=0.90)

    pane = new_pane(app)
    shot(pane, "new-tab", "05   /   New tab", CORAL, tile(CORAL))
    report.check("Tab sidebar selection", "kitty", "new-tab", (0.003, 0.07, 0.082, 0.27), (0.08, 0.85))
    report.check("New tab replaces image", "kitty", "new-tab", LEFT, (0.9, 1), color=CORAL, coverage=0.90)

    right = new_pane(app, split="right")
    shot(right, "split", "06   /   Right pane", BLUE, tile(BLUE), right=True)
    report.check("Unfocused pane dims", "new-tab", "split", LEFT, (0.9, 1), color=DIM_CORAL, coverage=0.90)
    report.check("Right split", "new-tab", "split", RIGHT, (0.9, 1), color=BLUE, coverage=0.90)
    shot(right, "repaint", "07   /   Repaint", (151, 214, 88), tile(TEAL), right=True)
    report.check("Active pane repaints", "split", "repaint", RIGHT, (0.9, 1), color=TEAL, coverage=0.90)
    report.check("Inactive pane stays intact", "split", "repaint", LEFT, (0, 0.001))


def main():
    report = Report(ROOT / "zig-out" / "macos-visual", {})
    try:
        if sys.platform != "darwin":
            raise RuntimeError("requires a macOS desktop session")
        import Quartz
        from .driver.macos import MacDriver

        if not Quartz.CGPreflightScreenCaptureAccess():
            raise RuntimeError("Screen Recording permission required for the terminal running make")
        bundle = BIN / "WispTerm.app"
        binary = bundle / "Contents" / "MacOS" / "WispTerm"
        report.build.update(version=subprocess.check_output([binary, "--version"], text=True).strip(),
                            platform=f"macOS {platform.mac_ver()[0]} · {platform.machine()}",
                            branch=subprocess.check_output(["git", "branch", "--show-current"],
                                                           cwd=ROOT, text=True).strip(),
                            commit=subprocess.check_output(["git", "describe", "--always", "--dirty"],
                                                           cwd=ROOT, text=True).strip())
        app = MacDriver(str(bundle), str(BIN / "wisptermctl"))
        with app.visual_window() as window_id:
            exercise(app, window_id, report)
    except Exception as exc:
        report.error = f"{type(exc).__name__}: {exc}"
        print(report.error, file=sys.stderr)
    return 0 if report.finish() else 1


if __name__ == "__main__":
    sys.exit(main())
