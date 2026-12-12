# macOS UI E2E 测试

本地运行的端到端 GUI 测试:启动隔离的真实 `WispTerm.app`,断言终端正文(经控制通道)
与窗口/菜单状态(经 Accessibility)。

## 运行

**macOS:**

```bash
make test-macos-e2e
```

会先按本机架构构建 `macos-app` + `wisptermctl`,确保 `pytest` 在位(缺则
`pip install --user pytest`),再用 `/usr/bin/python3 -m pytest tests/macos_e2e`。

**Linux:**

```bash
make test-linux-e2e
```

会先按 `x86_64-linux-gnu` 构建 `wispterm` + `wisptermctl`,确保 `pytest` 在位(缺则
`pip install --user pytest`),再用 `python3 -m pytest tests/macos_e2e`。

可用环境变量指向预构建产物,跳过默认 `zig-out` 路径:

```bash
WISPTERM_E2E_BINARY=/path/to/wispterm WISPTERM_E2E_CTL=/path/to/wisptermctl \
  python3 -m pytest tests/macos_e2e -v
```

只跑无需 GUI 的纯逻辑单测:

```bash
python3 -m pytest tests/macos_e2e -m "not e2e"
```

## macOS 视觉回归

在仓库根目录使用 Zig 0.17.1，保持桌面解锁，并在系统设置的「隐私与安全性 → 屏幕与系统音频录制」中允许运行测试的终端录屏。

```bash
make test-macos-visual
open zig-out/macos-visual/index.html
```

首次运行使用 `/usr/bin/python3` 在 `.zig-cache/visual-venv` 创建独立环境，安装
PyObjC Quartz、Pillow 和 pytest。测试会构建当前检出的应用和 `wisptermctl`，
在临时 HOME 下启动 100 列 × 30 行的真实窗口。控制通道负责发送 VT 数据、创建标签和分屏，
因此不需要辅助功能权限。这条路径不覆盖系统快捷键和菜单事件，相关测试仍使用 `make test-macos-e2e`。

每次运行会更新 `zig-out/macos-visual/` 下的结果。请在再次运行前复制要保留的报告目录。

- `index.html` 展示操作前后裁剪图、差异图和完整窗口截图。点击缩略图查看原图。
- `metrics.json` 记录分支、提交、窗口尺寸、检测区域、阈值和逐项结果。`passed` 表示整次运行的结果。
- 截图仅限测试进程的指定窗口。录屏不可用、窗口丢失、尺寸改变或检查失败都会让命令返回非零状态。

12 项检查覆盖真彩色、拉丁和中文文字、清屏、Kitty PNG 的左右色块、标签栏选中状态、
切换标签后的内容替换、分屏变暗、右分屏位置、活动分屏重绘和非活动分屏稳定性。
脚本先等待终端或布局状态，再确认连续两帧都出现当前步骤的彩色标记且画面稳定。
标记位于检测区域外，防止把上一帧或命令回显当成新画面。截图按内嵌色彩配置转换到 sRGB，
以本次操作前的画面为参照。任一颜色通道变化至少 24 级的像素在差异图上标白。
色块还需满足每通道 ±24 的颜色容差和至少 90% 的区域覆盖率。
文字检测检查指定位置的像素变化比例，不能识别每个字形是否正确。

## 前置条件

### macOS

- macOS + Xcode 或 Command Line Tools(提供 `/usr/bin/python3`)。
- **PyObjC**(非系统自带,需一次 pip):
  `/usr/bin/python3 -m pip install --user pyobjc-framework-Quartz pyobjc-framework-Cocoa`。
  未安装时 e2e 用例自动 skip 并给出该命令。
- **pytest**:`make` 入口会在缺失时自动 `pip install --user pytest`。
- 运行 pytest 的终端需在 **系统设置 → 隐私与安全性 → 辅助功能** 中授权
  (CGEvent 注入 + System Events 控制);未授权时 e2e 用例自动 skip 并提示。
- 解释器固定用 `/usr/bin/python3`(其 user-site 挂着 PyObjC);其他 python 可能没有 PyObjC。

### Linux

- Linux + X11/Wayland(需设置 `DISPLAY`)。
- **pytest**:`make` 入口会在缺失时自动 `pip install --user pytest`。
- **libsdl3** + **fontconfig**(运行时依赖):通常由包管理器提供,例如 Ubuntu/Debian 的
  `libsdl3-0` / `libfontconfig1`。
- **xdotool**(可选):真实键盘/鼠标路径需要它。控制通道测试(如 `test_smoke.py` 的
  echo 往返、`wisptermctl spawn`、OSC 标题、MCP discovery)在其缺失时也能跑;
  `test_linux_companion.py` 里的键编码/粘贴/分屏/标签/点击/缩放会 skip。
  安装:`sudo apt install xdotool`。
- **xclip**(可选):剪贴板读取需要它。`sudo apt install xclip`。
- **scrot**(可选):失败时截屏诊断需要它。`sudo apt install scrot`。

## 隔离

每次 session 用临时 `HOME`,在其中写 `config`(开启 `agent-control-enabled`、
关闭 `auto-update-check`)。Linux 写入 `$HOME/.config/wispterm`(与
`src/platform/dirs.zig` `configDirFromXdgOrHome` 一致;同时钉死
`XDG_CONFIG_HOME=$HOME/.config`,避免宿主机 XDG 泄漏)。所有 `wisptermctl`
调用带同一 `HOME` + XDG,只连测试实例,**不影响你正在用的开发实例**。

## 结构

- `driver/base.py` — 跨平台抽象接口(用例只依赖它)
- `driver/macos.py` — MacDriver:`open` 隔离启动 + CGEvent(键鼠,真实路径)+ osascript(菜单/AX)
  + wisptermctl(`send_text`/`get_text`,控制通道)
- `driver/linux.py` — LinuxDriver:隔离启动 + xdotool(键鼠,可选)+ wisptermctl(`send_text`/`get_text`/`spawn`,控制通道)。harness 的 `cmd` 在 Linux 上映射为 Ctrl(与 `keybind.zig` 默认一致)
- 纯逻辑模块(`panes`/`keycodes`/`wait`/`osascript` 构造/`ctl` 装配)有单元测试,无需 GUI
- `test_smoke.py` — 控制通道 echo 往返(启动 + 配置 + 控制服务 + shell + get-text),跨平台
- `test_linux.py` — Linux-only:首启无冻结(#599 回归),隔离 HOME;另有 config-dir / cmd→ctrl 单测
- `test_linux_companion.py` — Linux 伴侣用例:click-to-PTY、legacy 键编码、Ctrl+V 粘贴、窗口缩放→`stty size`、Shift+Enter CSI-u、键盘分屏/新标签、`wisptermctl spawn`、OSC 标题。不依赖 Quartz/AX/osascript
- `test_linux_mcp_discovery.py` — Linux 伴侣:带 `~/.config/wispterm/mcp.json` 仍能启动,且**不会**在启动时 spawn MCP server(discovery 推迟到 panel Test / `mcp_activate`;macOS 原用例的 launch handshake 断言已过时,保持不动)
- `test_menu.py` — Edit > Copy 菜单状态读取(osascript→AX,真实),macOS-only(Linux 无 AX,不移植)
- `test_quartz_input.py` — Quartz modifier flags 单测,macOS-only
- `test_keybinds.py` — 真实键盘入 PTY(跨平台);`test_cmd_c_copies_selection` 仍 xfail(无 select-all)
- `test_copilot_history.py` / `test_mcp_panel.py` — 模块级导入 MacDriver/Quartz,Linux 收集阶段忽略

## 已知限制(见 issue #279)

合成的输入**动作**(键盘、菜单点击)在"程序化启动"的测试实例里**不被处理**:事件能
到达 `-keyDown:`、`interpretKeyEvents:`→`insertText:` 也能触发,但字符/动作始终到不了
PTY;`File ▸ New Tab` 菜单点击也不改变标签数。仅**读取**(AX 菜单/窗口状态、`get-text`、
`panes`)和**控制通道写入**(`send-text`)可用。已排除环境因素:同样的 CGEvent 在本机能
正常打字进 TextEdit,`AXIsProcessTrusted()` 为真,Secure Input 关闭,实例为真实前台、窗口
为 key。疑似与"隔离实例启动即开 2 个 tab、`activeTab` 上报为 0"同源。

因此本期 harness 用**控制通道**做文本输入、用 **AX** 读菜单/窗口状态;真实键盘/菜单动作
路径待 [#279](https://github.com/xuzhougeng/wispterm/issues/279) 修复后,用 `driver/macos.py`
里保留的 `text()`/`key()`/`menu_click()`(CGEvent/osascript)直接接通,并取消
`test_keybinds.py` 的 skip。

## 扩展 / Windows

新增后端 `driver/windows.py`(`SendInput` via ctypes + UI Automation),
正文层(`get_text`/`wait_for`/`primary_pane`)直接复用;`conftest` 按平台选后端。

Linux 后端已实现(`driver/linux.py`,控制通道 + xdotool);Windows 按同样模式即可。
