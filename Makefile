.PHONY: debug release clean update-ghostty test-macos-e2e test-macos-visual test-linux-e2e

debug:
	zig build

release:
	zig build -Doptimize=fast

clean:
	rm -rf zig-out .zig-cache

GHOSTTY_VERSION ?= 1.1.0
update-ghostty:
	zig fetch --save=ghostty https://release.files.ghostty.org/libghostty-vt/$(GHOSTTY_VERSION)/libghostty-vt-$(GHOSTTY_VERSION).tar.gz

# macOS UI 端到端测试:按本机架构构建 .app + wisptermctl,确保 pytest 在位,再跑。
# 固定用 /usr/bin/python3(其 user-site 挂着 PyObjC)。需已授予运行终端"辅助功能"权限。
MACOS_TARGET := $(shell uname -m | sed 's/arm64/aarch64/')-macos
test-macos-e2e:
	zig build -Dtarget=$(MACOS_TARGET) macos-app
	zig build -Dtarget=$(MACOS_TARGET) wisptermctl
	/usr/bin/python3 -m pytest --version >/dev/null 2>&1 || /usr/bin/python3 -m pip install --user pytest
	/usr/bin/python3 -m pytest tests/macos_e2e -v

# Keep the screenshot dependencies local. No Accessibility/keyboard injection needed.
VISUAL_PYTHON := .zig-cache/visual-venv/bin/python
test-macos-visual:
	zig build -Dtarget=$(MACOS_TARGET) macos-app wisptermctl
	@test -x $(VISUAL_PYTHON) || /usr/bin/python3 -m venv .zig-cache/visual-venv
	@$(VISUAL_PYTHON) -c 'import Quartz, pytest; from PIL import ImageCms' 2>/dev/null || \
		$(VISUAL_PYTHON) -m pip install pyobjc-framework-Quartz 'Pillow>=10' pytest
	$(VISUAL_PYTHON) -m pytest -q tests/macos_e2e/test_visual.py tests/macos_e2e/test_ctl.py
	$(VISUAL_PYTHON) -m tests.macos_e2e.visual

# Linux UI 端到端测试:构建 Linux wispterm + wisptermctl,确保 pytest 在位,再跑。
# 需要 DISPLAY 已设置(X11/Wayland 会话)。xdotool 可选:控制通道测试在其缺失时也能跑。
test-linux-e2e:
	zig build -Dtarget=x86_64-linux-gnu -Doptimize=fast
	zig build -Dtarget=x86_64-linux-gnu wisptermctl
	python3 -m pytest --version >/dev/null 2>&1 || python3 -m pip install --user pytest
	python3 -m pytest tests/macos_e2e -v
