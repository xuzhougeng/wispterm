"""Region checks and offline artifacts for the macOS visual smoke test."""
import html
import io
import json
from pathlib import Path

from PIL import Image, ImageChops, ImageCms

# Compare the strongest channel so a red/blue swap cannot hide in luma.
CHANGE = 24
COLOR_TOLERANCE = 24


def load_rgb(path):
    with Image.open(path) as source:
        profile = source.info.get("icc_profile")
        rgb = source.convert("RGB")
    # macOS embeds the display profile, including Display P3 on wide-gamut Macs.
    if profile:
        rgb = ImageCms.profileToProfile(rgb, ImageCms.ImageCmsProfile(io.BytesIO(profile)),
                                        ImageCms.createProfile("sRGB"), outputMode="RGB")
    rgb.info.clear()  # avoid copying screen capture metadata to the report
    return rgb


def distance(a, b):
    if a.size != b.size:
        raise ValueError(f"window resized during capture: {a.size} → {b.size}")
    r, g, blue = ImageChops.difference(a, b).split()
    return ImageChops.lighter(ImageChops.lighter(r, g), blue)


def changed_fraction(delta):
    return sum(delta.histogram()[CHANGE:]) / (delta.width * delta.height)


def color_coverage(image, color):
    reference = Image.new("RGB", image.size, color)
    hist = distance(image, reference).histogram()
    return sum(hist[:COLOR_TOLERANCE + 1]) / sum(hist)


class Report:
    def __init__(self, directory: Path, build: dict):
        self.directory = directory
        directory.mkdir(parents=True, exist_ok=True)
        self.build = build
        self.frames = {}
        self.checks = []
        self.error = None

    def frame(self, name, image):
        path = f"{name}.png"
        image.save(self.directory / path)
        self.frames[name] = {"file": path, "size": image.size}

    def check(self, name, before, after, region, limits, *, color=None, coverage=0):
        """Compare normalized window coordinates, recording all checks even on failure."""
        a, b = (self.frames[key] for key in (before, after))
        if a["size"] != b["size"]:
            raise ValueError(f"window resized: {a['size']} → {b['size']}")
        w, h = a["size"]
        x0, y0, x1, y1 = box = tuple(round(p * n) for p, n in zip(region, (w, h, w, h)))
        if not (0 <= x0 < x1 <= w and 0 <= y0 < y1 <= h):
            raise ValueError(f"invalid region {region}")
        crops = []
        for frame in (a, b):
            with Image.open(self.directory / frame["file"]) as image:
                crops.append(image.crop(box))
        delta = distance(*crops)
        ratio = changed_fraction(delta)
        lo, hi = limits
        result = dict(name=name, before=before, after=after, box=box,
                      changed=ratio, limits=limits, passed=lo <= ratio <= hi)
        if color is not None:
            fraction = color_coverage(crops[1], color)
            result.update(color=color, coverage=fraction, minimum=coverage,
                          passed=result["passed"] and fraction >= coverage)
        paths = []
        # High-contrast mask of the exact pixels counted in the change ratio.
        mask = delta.point(lambda v: 255 if v >= CHANGE else 0)
        for kind, image in zip(("before", "after", "diff"), [*crops, mask]):
            path = f"{len(self.checks) + 1:02d}-{kind}.png"
            image.save(self.directory / path)
            paths.append(path)
        result["images"] = paths
        self.checks.append(result)
        print(f"{'PASS' if result['passed'] else 'FAIL'}  {name}  {ratio:.2%} changed", flush=True)

    def finish(self):
        passed = sum(c["passed"] for c in self.checks)
        ok = bool(self.checks) and not self.error and passed == len(self.checks)
        payload = dict(build=self.build, passed=ok, error=self.error,
                       change_threshold=CHANGE, color_tolerance=COLOR_TOLERANCE,
                       frames=self.frames, checks=self.checks)
        (self.directory / "metrics.json").write_text(
            json.dumps(payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        escape = html.escape
        parts = [_HEAD, f'<header><b>WispTerm · macOS</b><a href="metrics.json">JSON ↗</a></header>',
                 f'<h1 class="{"pass" if ok else "fail"}">{"PASS" if ok else "FAIL"} · {passed}/{len(self.checks)}</h1>',
                 f'<p>{escape(" · ".join(self.build.values()))}</p>']
        if self.error:
            parts.append(f'<pre class="fail">{escape(self.error)}</pre>')
        parts.append(f'<p>White marks a change of ≥ {CHANGE} in any sRGB channel. '
                     f'Color coverage allows ±{COLOR_TOLERANCE} per channel.</p>')
        for c in self.checks:
            status = "PASS" if c["passed"] else "FAIL"
            lo, hi = c["limits"]
            parts.append(f'<section><h2><b class="{status.lower()}">{status}</b> {escape(c["name"])}</h2>'
                         f'<p>Changed {c["changed"]:.2%} · expected {lo:.2%}–{hi:.2%}')
            if "color" in c:
                color = "#%02x%02x%02x" % c["color"]
                parts.append(f' · <i style="background:{color}"></i> {color} {c["coverage"]:.2%} · required ≥ {c["minimum"]:.2%}')
            parts.append('</p><div>')
            for label, path in zip((c["before"], c["after"], "Difference"), c["images"]):
                parts.append(_preview(label, path))
            parts.append('</div></section>')
        parts.append('<h2>Full windows</h2><div>')
        for name, frame in self.frames.items():
            parts.append(_preview(name, frame["file"]))
        parts.append('</div></main>')
        index = self.directory / "index.html"
        index.write_text("\n".join(parts), encoding="utf-8")
        print(f"Visual report: {index.resolve()}")
        return ok


def _preview(label, path):
    path = html.escape(path)
    return f'<a href="{path}"><img alt="{html.escape(label)}" src="{path}">{html.escape(label)}</a>'


_HEAD = """<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>WispTerm · macOS visual checks</title>
<style>
body{margin:0;background:#101722;color:#eef3fa;font:15px/1.5 system-ui}
main{max-width:1120px;margin:auto;padding:32px 5%}
header{display:flex;justify-content:space-between;letter-spacing:.04em}
h1{font-size:36px;margin:24px 0 0}h2{font-size:19px;margin:0}b{margin-right:12px}
.pass{color:#78dfbd}.fail{color:#ff998d}p,header{color:#b8c6d8}
section{border-top:1px solid #344154;padding:22px 0}pre{white-space:pre-wrap}
div{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:14px}
i{display:inline-block;width:12px;height:12px;border-radius:3px}
a{color:#9ecfff;text-decoration:none}img{display:block;width:100%;height:158px;
object-fit:contain;background:#080d14;border-radius:6px;margin:6px 0}
@media(max-width:680px){div{grid-template-columns:1fr}}
</style><main>"""
