"""Synthetic inputs exercise the visual gate without a display or GPU."""
import json

import pytest

pytest.importorskip("PIL")
from PIL import Image

from .visual_report import CHANGE, Report, changed_fraction, distance, load_rgb


def test_change_counts_threshold_in_any_channel():
    before = Image.new("RGB", (4, 1))
    after = before.copy()
    after.putdata([(CHANGE - 1, 0, 0), (CHANGE, 0, 0), (0, CHANGE, 0), (0, 0, CHANGE)])
    assert changed_fraction(distance(before, after)) == 0.75


def test_resize_cannot_pass_by_truncating_to_common_area():
    with pytest.raises(ValueError, match="resized"):
        distance(Image.new("RGB", (2, 2)), Image.new("RGB", (1, 2)))


def test_report_crops_only_its_region_and_writes_links(tmp_path):
    report = Report(tmp_path, {"version": "dev <branch>"})
    before = Image.new("RGB", (20, 10))
    after = before.copy()
    after.paste((255, 0, 0), (10, 0, 20, 10))
    report.frame("first", before)
    report.frame("second", after)
    report.check("left", "first", "second", (0, 0, 0.5, 1), (0, 0))
    report.check("right", "first", "second", (0.5, 0, 1, 1), (1, 1),
                 color=(255, 0, 0), coverage=1)
    assert report.finish()
    payload = json.loads((tmp_path / "metrics.json").read_text())
    assert payload["passed"]
    assert payload["checks"][1]["box"] == [10, 0, 20, 10]
    page = (tmp_path / "index.html").read_text()
    assert "dev &lt;branch&gt;" in page
    for check in payload["checks"]:
        for filename in check["images"]:
            assert load_rgb(tmp_path / filename).size == (10, 10)
            assert filename in page


@pytest.mark.parametrize("actual", [(0, 0, 0), (0, 0, 255)])
def test_missing_or_wrong_color_fails_even_if_pixels_change(tmp_path, actual):
    report = Report(tmp_path, {})
    report.frame("before", Image.new("RGB", (10, 10)))
    report.frame("after", Image.new("RGB", (10, 10), actual))
    report.check("red", "before", "after", (0, 0, 1, 1), (0.9, 1),
                 color=(255, 0, 0), coverage=0.9)
    assert not report.finish()
    assert report.checks[0]["coverage"] == 0


def test_capture_error_overrides_completed_checks(tmp_path):
    report = Report(tmp_path, {})
    report.frame("a", Image.new("RGB", (1, 1)))
    report.check("unchanged", "a", "a", (0, 0, 1, 1), (0, 0))
    report.error = "lost <window>"
    assert not report.finish()
    assert "lost &lt;window&gt;" in (tmp_path / "index.html").read_text()


def test_stable_shell_echo_does_not_count_as_presented_frame(tmp_path, monkeypatch):
    from . import visual

    stale = Image.new("RGB", (400, 300))
    stale.paste(visual.BLUE, (56, 33, 66, 42))  # matching color in the wrong pane
    current = stale.copy()
    current.paste(visual.BLUE, (238, 33, 249, 42))
    frames = iter([stale, stale, current, current])

    class App:
        home = tmp_path

        def capture_window(self, window_id, path):
            next(frames).save(path)

    monkeypatch.setattr(visual.time, "sleep", lambda _: None)
    report = Report(tmp_path, {})
    visual.capture(App(), 7, report, "split", visual.BLUE, right=True)
    assert next(frames, None) is None
    assert load_rgb(tmp_path / "split.png").getpixel((240, 34)) == visual.BLUE


def test_capture_refuses_missing_or_replaced_window(monkeypatch):
    pytest.importorskip("Quartz")
    from .driver import macos
    driver = object.__new__(macos.MacDriver)
    monkeypatch.setattr(driver, "_frontmost_window_id", lambda: 42)
    calls = []
    monkeypatch.setattr(macos.subprocess, "run", lambda args, **kwargs: calls.append(args))
    for unavailable in (None, 0, 41):
        with pytest.raises(RuntimeError, match="no longer visible"):
            driver.capture_window(unavailable, "test.png")
    assert not calls
    driver.capture_window(42, "test.png")
    assert calls == [["/usr/sbin/screencapture", "-x", "-l", "42", "-o", "test.png"]]
