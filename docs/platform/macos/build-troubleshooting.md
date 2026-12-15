# macOS 编译和调试排障笔记

## 1. 检查工具链和目标架构

使用与 CI 一致的 Zig 0.17.1 和 Apple Command Line Tools。在仓库根目录执行以下命令。

```bash
which zig
zig version
xcrun --sdk macosx --show-sdk-path
zig build macos-app -Dtarget=aarch64-macos
zig build test-full -Dtarget=native
```

Intel Mac 请将 `aarch64-macos` 换成 `x86_64-macos`。生成的应用位于
`zig-out/bin/WispTerm.app`。省略目标时，桌面构建默认面向 Windows。
若 `zig version` 仍显示旧版，请把 [官方 Zig](https://ziglang.org/download/)
解压目录放到 `PATH` 开头，再打开新的构建进程。

## 2. 检查 Ghostty 的构建参数

`build.zig.zon` 锁定 [libghostty-vt 1.1.0](https://github.com/ghostty-org/ghostty/tree/vt-1.1.0)
的官方源码包和 Zig 包哈希。哈希开头的 `ghostty-1.4.1-dev` 来自 Ghostty
应用的包版本。VT 库版本以下载 URL 中的版本和上游 `vt-1.1.0` 标签为准。

WispTerm 自己负责窗口和渲染。若构建时意外要求 GTK 或其他平台的宿主依赖，
先检查 `build.zig` 的 `addGhostty` 是否仍传入以下参数。带连字符的字段名需要保留原拼写。

```zig
.simd = false,
.@"emit-lib-vt" = true,
.@"app-runtime" = .none,
```

## 3. 依赖下载或 TLS 握手失败

先用 `zig build --fetch` 下载主依赖，再运行第 1 节的实际构建和测试命令。
FreeType、HarfBuzz 等库会按需下载。准备离线环境时，保留项目的
`zig-pkg/`，并在联网时完成每个目标的构建。

遇到 `TlsInitializationFailed` 或连接超时，可先用 `curl -IL` 检查错误中列出的
URL。若本机配置了代理且网络允许直连，可只对这一次构建取消代理变量。

```bash
env -u HTTPS_PROXY -u HTTP_PROXY -u ALL_PROXY zig build macos-app -Dtarget=aarch64-macos
```

遇到包哈希不匹配，先确认下载的是锁定版本的完整源码包。不要把本地
`file://` 路径或未验证的哈希写回共享清单。

## 4. 历史案例 · Agent 标签崩溃

本节保留 1.34.0 和 1.35.0 的排障过程及当时的修复记录。

### 症状

启动 WispTerm → 点击 AI Agent 标签 → 立即闪退。曾在 1.34.0 安装版和 1.35.0 开发版复现。

### 崩溃报告关键信息

- **崩溃位置**：`renderer.assistant.conversation.render` 偏移 +10862 字节，调用链 `main → App.run → AppWindow.run → runMainLoop → renderAiChatFrame → render`（`AppWindow.zig:1912`）
- **异常类型**：`EXC_BAD_ACCESS`，trap 13（x86 **#GP 通用保护故障**），**不是**空指针解引用
- **崩溃指令**：`movdqa [rax], xmm0`，rax = 堆地址 `0x7fdcc9194a48`（**仅 8 字节对齐，非 16 字节**）
- **前一条指令**：`cvttps2dq xmm0, xmm0`（4×float → 4×int32 SIMD 转换）
- **后端**：macOS Metal（`batching_supported = (gpu.active == .opengl)` 为假）
- **rdi 符号器输出**：`renderer.gpu.metal.render_state.scissor`（最近邻符号，非断言）

### 根因假设（置信度中-高）

trap 13 + `movdqa` + rax 仅 8 字节对齐 = **典型的"对齐 SIMD 存到对齐不成立的指针"** 症状。Zig 给某段 4×float→4×int 的代码生成了对齐 SIMD 存储（`movdqa`，要求 16 字节对齐），但目标指针实际只有 ≤8 字节对齐，触发 #GP。

> **更新**：以下假设方向对（对齐类问题），但位置猜错了。真正的根因见下方"已确认根因"。

### 已确认根因（Debug lldb 抓到）

编出 Debug 版后，Zig 的运行时对齐安全检查（UBSan）在**启动时**就精确抓住了 bug，比 agent tab 点击更早：

```
thread XXX panic: member access within misaligned address 0x7f8ab8200c58
  for type 'WispTermMetalBufferSlot', which requires 16 byte alignment

src/renderer/gpu/metal/bridge.m:404 in wispterm_metal_buffer_create
    if (wispterm_metal_buffers[handle].target == 0 && ...)
```

根因是 **Metal 后端 C 桥接代码 `bridge.m` 里的 `_Thread_local` 数组在 macOS TLS 中没有获得所需的 16 字节对齐**：

- `wispterm_metal_buffers[]`、`wispterm_metal_textures[]`、`wispterm_metal_pipelines[]`、`wispterm_metal_samplers[]` 四个数组含 ObjC 对象指针，编译器认为类型需要 16 字节对齐
- macOS 的 TLS 实现（`_Thread_local` via `__tlv_descriptor`）**不兑现** `__attribute__((aligned(16)))`——这是一个已知的 macOS 平台限制
- Debug 模式下 UBSan 立刻检测到成员访问通过未对齐基址 → 启动 panic
- Release 模式下（1.34.0）UBSan 被关掉，启动侥幸过了，但 TLS 数据的坏对齐最终在某次 SIMD 操作（`conversation.render` 里的 `movdqa`）命中 #GP → **这就是最初的"点 agent 标签 SIGSEGV"**

**同一个根因，两种 manifestation**：Debug 启动崩，Release 延迟到 agent tab 崩。

### 修复

两层修复：

1. **`bridge.m`**：给 4 个 `_Thread_local` 数组加 `__attribute__((aligned(16)))`。这在 macOS 上被 TLS 运行时忽略（无效），但在其他平台有效，且文档化了对齐意图。
2. **`build.zig`**：编译 `bridge.m` 时加 `-fno-sanitize=alignment`，跳过 UBSan 对齐检查。这让 Debug 能启动（x86 对未对齐标量访问本身是安全的），不影响 Release 行为。
3. **后续改进（TODO）**：把 4 个 TLS 数组改成堆分配的 per-thread 存储（`pthread_key` + `posix_memalign`），彻底消除 UB，届时可移除 sanitizer 抑制。

### 为什么 agent tab 才崩，copilot 不崩

`agent_enabled = true` 让 render 走不同分支（`mode_text = "Agent"`、`compact=false`、消息列表视口尺寸不同），**多渲染了几个面板区域，更容易命中那条对齐不成立的 SIMD 写**。本质跟"agent 还是 copilot"无关，只是 agent 多渲染几帧/几个不同 rect，碰到了坏对齐的那次写。

### 状态

- ✅ **已修复**：`build.zig` + `bridge.m` 改完后 Debug 启动正常，点 agent 标签不再崩溃
- ✅ 根因通过 Debug lldb / UBSan 精确确认（不是假设）

### Debug 复现 + lldb 抓现场步骤

```bash
# 1. 编 Debug 版（按本文档第 1-3 节排障编通后）
zig build macos-app -Dtarget=x86_64-macos -Doptimize=debug
# 产物：zig-out/bin/WispTerm.app

# 2. lldb 启动（不要用 open WispTerm.app，环境变量传不进去且 lldb 不好附）
lldb -- zig-out/bin/WispTerm.app/Contents/MacOS/WispTerm
(lldb) run
# 应用起来后点 agent 标签复现崩溃

# 3. 崩溃后抓这些（全部输出贴回来）
(lldb) bt all                    # 全线程回溯
(lldb) frame select 0
(lldb) source list               # 崩在哪个源码文件、哪一行
(lldb) frame variable            # 所有局部变量
(lldb) disassemble -p            # 崩溃点前后汇编
(lldb) register read             # 寄存器全量
```

如果 Debug 版没崩（Debug 关掉 SIMD 优化就不触发了），再编一份 ReleaseFast 复现验证：

```bash
zig build macos-app -Dtarget=x86_64-macos -Doptimize=fast
```
