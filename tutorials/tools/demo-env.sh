#!/usr/bin/env bash
# 教程演示环境（macOS）。
#
# WispTerm 在 macOS 上把配置、SSH 主机、AI 配置和对话历史都放在
# $HOME/Library/Application Support/wispterm 下。本脚本用一个独立的 HOME
# 启动 WispTerm，这样截图和录屏里不会出现你自己的服务器、密钥和历史记录，
# 也不会改动你日常使用的配置。
#
# 用法：
#   tutorials/tools/demo-env.sh setup            生成/刷新演示环境
#   tutorials/tools/demo-env.sh launch           启动演示用 WispTerm（会先 setup）
#   tutorials/tools/demo-env.sh focus            把演示窗口切到最前面
#   tutorials/tools/demo-env.sh bounds           打印演示窗口的 id、位置和大小
#   tutorials/tools/demo-env.sh shot <输出.png>   截取演示窗口（不带阴影），并缩到 1600 像素宽
#                                               （运行它的终端需要有"录屏"权限）
#   tutorials/tools/demo-env.sh stop             关闭由 launch 启动的那个实例
#   tutorials/tools/demo-env.sh reset            删除演示环境
#
# 环境变量：
#   WISPTERM_DEMO_HOME  演示 HOME，默认 tutorials/.demo-home（已加入 .gitignore）
#   WISPTERM_DEMO_APP   WispTerm.app 路径，默认 /Applications/WispTerm.app
#   WISPTERM_SHOT_WIDTH 截图输出宽度（像素），默认 1600；设为 0 保留原始分辨率
#
# Windows 上的截图流程见 docs/development.md 的 "Windows UI Automation" 一节，
# 把 APPDATA 指到独立目录即可得到同样的隔离效果。
set -euo pipefail

TOOLS_DIR="$(cd "$(dirname "$0")" && pwd)"
TUTORIALS_DIR="$(dirname "$TOOLS_DIR")"
DEMO_HOME="${WISPTERM_DEMO_HOME:-$TUTORIALS_DIR/.demo-home}"
APP="${WISPTERM_DEMO_APP:-/Applications/WispTerm.app}"
SHOT_WIDTH="${WISPTERM_SHOT_WIDTH:-1600}"
MARKER="$DEMO_HOME/.wispterm-tutorial-demo"
PID_FILE="$DEMO_HOME/.wispterm-demo.pid"
CONFIG_DIR="$DEMO_HOME/Library/Application Support/wispterm"

setup() {
  mkdir -p "$CONFIG_DIR"
  # SSH 下载的默认落点是 ~/Downloads；WispTerm 不会自己建这个目录。
  mkdir -p "$DEMO_HOME/Downloads"
  touch "$MARKER"

  if [ ! -f "$CONFIG_DIR/config" ]; then
    cat > "$CONFIG_DIR/config" <<'EOF'
# WispTerm 教程演示配置（由 tutorials/tools/demo-env.sh 生成）
language = zh-CN
font-size = 15
window-width = 110
window-height = 29
auto-update = off
EOF
  fi

  # 中性的提示符：截图里不出现真实用户名和主机名。
  cat > "$DEMO_HOME/.zshrc" <<'EOF'
export LANG=en_US.UTF-8
PROMPT='%F{green}xiaolin@laptop%f %F{blue}%~%f %# '
HISTFILE=~/.zsh_history
alias ll='ls -lh'
EOF
  touch "$DEMO_HOME/.hushlogin"

  # 每次 setup 都还原演示项目，保证每期教程从同一个起点开始。
  rm -rf "$DEMO_HOME/rnaseq-demo"
  cp -R "$TUTORIALS_DIR/demo-data/rnaseq-demo" "$DEMO_HOME/rnaseq-demo"
  echo "演示环境已就绪：$DEMO_HOME"
}

demo_pid() {
  [ -f "$PID_FILE" ] || return 1
  local pid
  pid="$(cat "$PID_FILE")"
  kill -0 "$pid" 2>/dev/null || return 1
  echo "$pid"
}

launch() {
  setup
  if pid="$(demo_pid)"; then
    echo "演示实例已在运行（pid $pid）"
    return
  fi
  local binary="$APP/Contents/MacOS/WispTerm"
  [ -x "$binary" ] || { echo "找不到 $binary，请设置 WISPTERM_DEMO_APP" >&2; exit 1; }
  HOME="$DEMO_HOME" nohup "$binary" --working-directory "$DEMO_HOME/rnaseq-demo" \
    > "$DEMO_HOME/.wispterm-demo.log" 2>&1 &
  echo $! > "$PID_FILE"
  echo "已启动演示实例（pid $!），版本：$("$binary" --version 2>/dev/null | head -1)"
}

focus() {
  local pid
  pid="$(demo_pid)" || { echo "演示实例没有运行，先执行 launch" >&2; exit 1; }
  swift "$TOOLS_DIR/activate_pid.swift" "$pid"
}

bounds() {
  local pid
  pid="$(demo_pid)" || { echo "演示实例没有运行，先执行 launch" >&2; exit 1; }
  swift "$TOOLS_DIR/window_info.swift" "$pid"
}

shot() {
  local out="${1:?用法：demo-env.sh shot <输出.png>}"
  local pid window
  pid="$(demo_pid)" || { echo "演示实例没有运行，先执行 launch" >&2; exit 1; }
  window="$(swift "$TOOLS_DIR/window_info.swift" "$pid" | cut -d" " -f1)"
  [ -n "$window" ] || { echo "找不到演示窗口" >&2; exit 1; }
  mkdir -p "$(dirname "$out")"
  # -o 去掉窗口阴影，-x 不播放快门声，-l 只截指定窗口。
  screencapture -x -o -l "$window" "$out"
  if [ "$SHOT_WIDTH" != "0" ]; then
    sips --resampleWidth "$SHOT_WIDTH" "$out" > /dev/null
  fi
  echo "$out"
}

stop() {
  if pid="$(demo_pid)"; then
    kill "$pid"
    echo "已关闭演示实例（pid $pid）"
  fi
  rm -f "$PID_FILE"
}

reset() {
  stop
  # 只删除带标记文件的目录，避免 WISPTERM_DEMO_HOME 指错时误删。
  if [ -f "$MARKER" ]; then
    rm -rf "$DEMO_HOME"
    echo "已删除 $DEMO_HOME"
  fi
}

case "${1:-}" in
  setup) setup ;;
  launch) launch ;;
  focus) focus ;;
  bounds) bounds ;;
  shot) shift; shot "$@" ;;
  stop) stop ;;
  reset) reset ;;
  *) sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
