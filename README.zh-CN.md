<h1 align="center">
  <img src="docs/assets/wispterm.png" width="84" alt=""><br>
  WispTerm
</h1>

<p align="center">
  <strong>在同一个终端里管理本地命令、SSH 连接和编程智能体。</strong><br>
  Windows · macOS · Linux （实验版）
</p>

<p align="center">
  <a href="https://github.com/xuzhougeng/wispterm/releases/latest"><strong>下载最新版</strong></a> ·
  <a href="#文档">文档</a> ·
  <a href="#键盘快捷键">快捷键</a> ·
  <a href="https://xuzhougeng.github.io/wispterm/tutorials/">中文教程</a> ·
  <a href="README.md">English</a>
</p>

<p align="center">
  <a href="https://github.com/xuzhougeng/wispterm/releases/latest"><img src="https://img.shields.io/github/v/release/xuzhougeng/wispterm?color=5de4c7&amp;labelColor=202431" alt="最新发行版"></a>
  <a href="https://github.com/xuzhougeng/wispterm/releases"><img src="https://img.shields.io/github/downloads/xuzhougeng/wispterm/total?color=89ddff&amp;labelColor=202431" alt="下载量"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/xuzhougeng/wispterm?color=c4b5fd&amp;labelColor=202431" alt="MIT"></a>
</p>

[![Windows 上的 WispTerm，左侧为 Git 改动和测试结果，右侧为 Markdown 构建报告](docs/assets/wispterm-workspace.png)](docs/assets/wispterm-workspace.png)

## 下载

在 [GitHub 最新发行版](https://github.com/xuzhougeng/wispterm/releases/latest) 的 **Assets** 中选择对应文件。只有使用终端自动化或智能体会话钩子时，才需要另行下载 `wisptermctl`。

- **Windows x64** · 运行 **setup** 安装到当前用户，或下载 **portable** 解压运行。两者都支持原地更新。
- **macOS** · Apple 芯片选 **aarch64**，Intel 芯片选 **x86_64**。支持 macOS 13 及以上版本，macOS 12 尽力兼容，尚未实机验证。
- **Linux x86_64** · 给 **AppImage** 添加执行权限后运行。Linux 版仍处于实验阶段。

<details>
<summary>Windows 内嵌浏览器、显卡兼容与右键菜单</summary>

需要内嵌浏览器时，可选自带 WebView2 加载器的 **portable-compat**。默认的 Direct3D 11 无法启动或显示异常时，可试用 **portable-opengl**。

要在文件夹和空白区域的右键菜单中加入「在 WispTerm 中打开」，请在受信任的签名包中运行 `Add-Context-Menu.cmd`。运行 `Remove-Context-Menu.cmd` 即可移除。详见 [Windows 右键菜单](docs/windows-context-menu.md)。

</details>

## 功能特性

### 从终端输出直接打开文件

在 Git 仓库里运行 `git ls-files`，按住 <kbd>Ctrl</kbd>（macOS 用 <kbd>⌘</kbd>）点击文件路径，就能在命令旁边预览文件。[文件浏览器](docs/file-explorer.md)会跟随当前分屏切换到本机、WSL 或 SSH 目录。分析任务跑完后，可以同时查看结果图、CSV 表格和 Markdown 报告。

### 找到正在等你回复的智能体

按 <kbd>Ctrl</kbd> + <kbd>Shift</kbd> + <kbd>P</kbd>（macOS 用 ⌘⇧P）打开**命令中心**，选择**智能体会话**。等待输入的会话排在最前，按回车就能跳到对应分屏。

- **接着上次的工作。** [启动时恢复会话](docs/agent-control.md#program-resume)可以在原分屏和项目目录里续接本地 Claude Code 和 Codex 对话。需要信任会话钩子，并开启本地控制和启动恢复。
- **带着报错提问。** 选中终端输出，选择「发送给 Copilot」，选中的内容就会出现在[对话](docs/ai-agent.md)的上下文卡片里。确认内容后再发送问题。
- **自动执行任务。** 用 [wisptermctl](docs/agent-control.md) 给分屏命名、启动任务、获取退出码，或订阅 JSON 事件流。本地控制默认关闭。

### 在本机和服务器之间工作

通过 [SSH 端口转发](docs/port-forwarding.md)在内嵌浏览器里打开远程服务。把常用的标签页和分屏保存成工作区配方，下次直接恢复布局。还可以在多台电脑间[加密同步](docs/sync.md) SSH 主机、模型配置、密码和智能体历史。

### 控制另一台电脑

在一台电脑上操作另一台电脑的终端，比如用笔记本操作工作站。被控制的电脑要运行 WispTerm 1.50 或更新版本（Windows 或 macOS）；你手边这台只需要 [`wisptermctl`](docs/agent-control.md#control-another-device)，Windows、macOS、Linux 都行。两台电脑通过你自己部署的[中继](remote/README.md)连接。

配置可以交给任何编程智能体。一共三段 prompt，分别用来部署中继、配置被控制的电脑、配置你手边的电脑。

**1. 部署中继。** 需要一台 Linux 服务器和一个指向它的域名。把下面这段发给服务器上的智能体，或者能用 SSH 连上服务器的电脑上的智能体，先填好服务器和域名两行。已经有用 WispTerm 1.50 或更新版本的代码部署的中继，就跳过这一步。没有服务器的话，也可以[部署到 Cloudflare Workers](remote/README.md#option-a--cloudflare-workers)（英文）。

```text
请部署一个 WispTerm Remote 中继，让我的几台电脑通过它互相连接。
服务器：<“本机”，或 SSH 地址，例如 root@203.0.113.10>
域名：<relay.example.com>

1. 服务器或域名没有填，就停下来问我。先检查域名是否解析到这台服务器，以及有没有 Docker Compose、nginx 和 certbot。安装软件、在防火墙上开放 80 和 443 端口之前先问我。如果服务器上已经有网站在运行，就在现有的 Web 服务器里加上这个域名，不要动其他站点。
2. 在服务器上克隆 https://github.com/xuzhougeng/wispterm ，按 remote/README.md 的 B2 一节部署。如果已经装过中继，就更新它，保留原来的 .env。
3. 新部署时由你来写 remote/.env，只允许所有者读取：ADMIN_USERNAME=admin，随机生成管理员密码并把哈希填入 ADMIN_PASSWORD_HASH，再随机生成 SESSION_SIGNING_SECRET 和 RELAY_KEY（openssl rand -hex 32）。RELAY_KEY 是中继口令，防止别人白用我的流量。如果我有电脑只能停留在 WispTerm 1.52.0 或更早版本，或者 wisptermctl 1.0.0，就不要设置它，因为旧版发不出口令；不清楚就问我。把密码存到服务器上一个只有所有者能读的文件里，告诉我密码和口令分别在哪、怎样把口令复制到我的剪贴板，但不要把它们显示出来。
   如果已有的中继没有 RELAY_KEY，告诉我，但我同意之前不要加：加了以后，每台电脑都要填口令并重新配对。
4. nginx 配置会用到 HTTPS 证书，所以先申请证书，再启用配置。申请前问我用哪个邮箱、是否同意 Let's Encrypt 的条款。确认证书会自动续期。8787 端口只监听 127.0.0.1，不要改。
5. 用下面的命令检查。没有设置 RELAY_KEY 时，返回的第一行必须有 101 Switching Protocols，之后出现超时是正常的。设置了的话，第一行必须是 401，加上请求头 Authorization: Bearer <口令> 之后才是 101；带口令的检查在服务器上做，从 .env 读取口令，不要显示出来。
   curl -sSi --http1.1 -m 5 -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' 'https://<域名>/ws/controller?session=check'
   最后把中继地址 https://<域名> 告诉我，并说明有没有设置中继口令。
```

**2. 在被控制的电脑上。** 先填好开头三行，中继地址就是第 1 步得到的地址。

```text
请配置这台电脑，让我能从另一台电脑控制它的 WispTerm。
中继地址：<https://your-relay.example.com>
权限：read（要让另一台电脑能输入和运行命令，就改成 write）
另一台电脑的名字：laptop

1. 直接在这台电脑上操作，不要通过 SSH。如果你在 WSL 里，用 Windows 版的 wisptermctl.exe。中继地址没有填，就停下来问我。
2. 如果 wisptermctl --help 里没有 host enable，就到 GitHub 仓库 xuzhougeng/wispterm 的 releases 里，找标签以 wisptermctl-v 开头的最新一版（v 开头的是 WispTerm 本体），下载其中的 zip，用 GitHub releases API 列出的 sha256 digest 校验，再把适合本机系统的那个程序复制到我用户 PATH 里的目录。已经装过的，替换前先问我。
3. 运行：wisptermctl host enable --relay <中继地址> --access <权限>
   如果提示中继需要口令（wants a relay key），请我把口令复制到这台电脑的剪贴板，然后加上 --relay-key clipboard 再运行一次。口令是秘密：不要读剪贴板，也不要让我粘贴给你。如果提示没有 --relay-key 这个选项，说明 wisptermctl 早于 1.1.0；WispTerm 本体也需要 1.52.0 之后的版本。
4. 运行：wisptermctl pair <另一台电脑的名字>
   配对码会放进我的剪贴板。它等同于密码：不要读剪贴板，也不要用 --print。提醒我把它带到另一台电脑。
5. 如果 wisptermctl 提示 WispTerm 还没连上中继，请我自己退出并重新打开 WispTerm。你不要去重启它，因为你可能就运行在它里面。之后 wisptermctl host status 应该显示 "online":true。
```

**3. 在你手边的电脑上。** 不用填任何内容。

```text
请配置这台电脑，让我能用 wisptermctl 控制另一台电脑上的 WispTerm。这台电脑不需要安装 WispTerm。

1. 如果 wisptermctl --help 里没有 host enable，就到 GitHub 仓库 xuzhougeng/wispterm 的 releases 里，找标签以 wisptermctl-v 开头的最新一版（v 开头的是 WispTerm 本体），下载其中的 zip，用 GitHub releases API 列出的 sha256 digest 校验，再把适合本机系统的那个程序复制到我用户 PATH 里的目录。已经装过的，替换前先问我。
2. 请我把另一台电脑上的配对码复制到这台电脑的剪贴板，等我说好了再继续。它等同于密码：不要让我粘贴给你，也不要读剪贴板。
3. 运行：wisptermctl add ws --clipboard
4. 运行：wisptermctl --remote ws panes
   能列出另一台电脑的面板，就说明配好了。
```

配好以后，直接告诉智能体要做什么，例如：*用 `wisptermctl --remote ws` 在我的工作站上跑测试，告诉我退出码*。拿到**可写**（write）权限的设备能在对方电脑上运行任意命令，所以只配对你信得过的电脑。命令、权限和取消配对的方法见[控制另一台设备](docs/agent-control.md#control-another-device)（英文）。

<details>
<summary>终端渲染、智能体工具与隐私</summary>

- **字体和主题**　WispTerm 使用 Zig 和 [libghostty-vt](https://github.com/ghostty-org/ghostty)，通过系统字体发现、FreeType 和自绘字符处理字体回退与制表线。内置 450 多套主题，支持背景图和 GLSL 着色器。远程 Shell 可通过 [Kitty 图形协议](docs/media.md)直接显示图片和 PDF。
- **对话管理**　可接入兼容 OpenAI 的模型，用 `/model` 切换配置，排队发送后续问题，或从历史节点分叉。支持检索 Copilot 历史、导出 Markdown 和提炼本地技能。AI 历史浏览器还能查看本机、WSL 和 SSH 上的 Codex、Claude Code、Kimi Code 与 OpenCode 会话。
- **状态检测**　WispTerm 优先读取 OSC 7501 状态报告，其次使用会话钩子，最后根据屏幕内容判断。运行 `wisptermctl skill setup` 可[为 Claude Code 和 Codex 安装钩子](docs/agent-control.md#claude-code-and-codex-integration)。
- **密码保护**　密码库通过 Windows DPAPI 或 macOS 钥匙串保护密钥。每次明确批准后，`password_input` 才会把密码输入终端，密码不会进入对话记录。
- **远程访问**　可选的[网页控制台和中继](remote/README.md)默认关闭。

</details>

## 文档

**B 站视频教程**　日常开发和办公看 [WispTerm 实用技巧](https://space.bilibili.com/249108235/lists/8423637?type=season)，可按期查找[配套练习](tutorials/tips/)。第一次接触生信可以跟着 [WispTerm 生信入门](https://space.bilibili.com/249108235/lists/9810425?type=season) 的 12 期视频做完一个[示例项目](tutorials/README.md)。

[**文档索引**](docs/README.md) · [中文图文教程](https://xuzhougeng.github.io/wispterm/tutorials/) · [给生物学家的入门教程](tutorials/README.md) · [配置](docs/configuration.md) · [媒体](docs/media.md) · [模型接入](docs/ai-agent.md) · [Magpie](docs/magpie.md) · [SSH 转发](docs/port-forwarding.md) · [常见问题](docs/faq.md) · [开发指南](docs/development.md)

## 键盘快捷键

| 操作 | Windows / Linux | macOS |
| --- | --- | --- |
| 打开命令中心 | Ctrl+Shift+P | Cmd+Shift+P |
| 新建会话 | Ctrl+Shift+T | Cmd+Shift+T |
| 向右 / 向下分屏 | `Ctrl+Shift++` / `Ctrl+Shift+-` | `Cmd+Shift++` / `Cmd+Shift+-` |
| 撤销关闭标签页或分屏 | Ctrl+Shift+U | Cmd+Shift+U |
| 打开或收起 Copilot | Ctrl+Shift+A | Cmd+Shift+A |
| 打开设置 | Ctrl+, | Cmd+, |

<details>
<summary>全部快捷键、自定义按键与 SSH 延迟显示</summary>

| 操作 | Windows / Linux | macOS |
| ---- | --------------- | ----- |
| 显示/隐藏 Quake 下拉窗口 | <kbd>Ctrl+&#96;</kbd> | <kbd>Ctrl+&#96;</kbd> |
| 打开命令中心 | **Ctrl+Shift+P** | **Cmd+Shift+P** |
| 新建会话（会话启动器） | **Ctrl+Shift+T** | **Cmd+Shift+T** |
| 新建窗口 | **Ctrl+Shift+N** | **Cmd+Shift+N** |
| 切换标签侧边栏 | **Ctrl+Shift+B** | **Cmd+Shift+B** |
| 向右分屏 | **Ctrl+Shift++** | **Cmd+Shift++** |
| 向下分屏 | **Ctrl+Shift+-** | **Cmd+Shift+-** |
| 切换文件浏览器侧边栏 | **Ctrl+Shift+Alt+E** | **Cmd+Shift+Opt+E** |
| 切换 AI Copilot 侧边栏（当前终端） | **Ctrl+Shift+A** | **Cmd+Shift+A** |
| 选择已保存的 Copilot 对话并在侧边栏中重新打开 | **Ctrl+Shift+R** | **Cmd+Shift+R** |
| 预览文件（终端内 Ctrl/Cmd 单击，或文件浏览器中双击） | Ctrl 单击 | Cmd 单击 |
| 在图库中查看上一张 / 下一张图片或 PDF（预览面板聚焦时） | Left / Right | Left / Right |
| PDF 预览上一页 / 下一页（PDF 预览面板聚焦时） | PageUp / PageDown | PageUp / PageDown |
| 下载 SSH 远程文件 | 在 SSH 输出中 Ctrl+Shift 单击路径 | 在 SSH 输出中 Cmd+Shift 单击路径 |
| 关闭聚焦的面板、标签页或窗口 | **Ctrl+Shift+W** | **Cmd+W** |
| 恢复最近关闭的标签页或分屏 | **Ctrl+Shift+U** | **Cmd+Shift+U** |
| 最大化或还原窗口 | **Alt+Enter** | **Opt+Enter** |
| 增大 / 减小字号 | **Ctrl++** / **Ctrl+-** | **Cmd++** / **Cmd+-** |
| 复制终端选区或 AI 聊天选区/记录 | **Ctrl+Shift+C** | **Cmd+C** |
| 从上一次终端单击锚点开始选择 | 在终端文本上 Shift 单击 | 在终端文本上 Shift 单击 |
| tmux 鼠标模式开启时选择终端文本 | **Shift 拖选** | **Shift 拖选** |
| 选择 AI 回答的一部分 | 拖选 AI 回答文本 | 拖选 AI 回答文本 |
| 选择并复制 AI 回答的一部分 | Shift 拖选 AI 回答文本 | Shift 拖选 AI 回答文本 |
| 复制 Agent 提问或选项的一部分（直接单击仍是选择该选项） | 拖选提问卡片文本后按 **Ctrl+C**（或 Shift 拖选） | 拖选提问卡片文本后按 **Cmd+C**（或 Shift 拖选） |
| 选择 AI 聊天输入；输入为空时选择整段记录 | 在 AI 聊天中 **Ctrl+A** | 在 AI 聊天中 **Cmd+A** |
| 复制 AI 聊天选区或完整记录 | 在 AI 聊天中 **Ctrl+C** | 在 AI 聊天中 **Cmd+C** |
| 删除选中的已保存智能体会话 | 在智能体历史中 **D** / **Delete** | 在智能体历史中 **D** / **Delete** |
| 搜索已保存的副驾历史 | 命令中心副驾历史中输入 / Backspace | 命令中心副驾历史中输入 / Backspace |
| 切换副驾历史来源筛选 | 命令中心副驾历史中 Tab | 命令中心副驾历史中 Tab |
| 移动选中的副驾历史行 | 命令中心副驾历史中 Up / Down | 命令中心副驾历史中 Up / Down |
| 重开选中的副驾历史行 | 命令中心副驾历史中 Enter | 命令中心副驾历史中 Enter |
| 删除选中的副驾历史行 | 命令中心副驾历史中 Delete | 命令中心副驾历史中 Delete |
| 从副驾历史打开对话中心 | 点击 **Open Center** / **对话中心**，或 **Ctrl+Enter** | 点击 **Open Center** / **对话中心**，或 **Cmd+Enter** |
| 在对话中心恢复对话 | **Enter** | **Enter** |
| 按来源/日期筛选对话中心 | 点击左栏，或 Left/Right 后 Up/Down | 点击左栏，或 Left/Right 后 Up/Down |
| 编辑 AI 历史筛选条件 | 在 AI 历史中输入 / Backspace | 在 AI 历史中输入 / Backspace |
| 移动选中的 AI 历史会话 | AI 历史中 Up / Down | AI 历史中 Up / Down |
| 恢复选中的 AI 历史会话 | AI 历史中 Enter | AI 历史中 Enter |
| 预览选中的 AI 历史记录 | AI 历史中 Space | AI 历史中 Space |
| 下载选中的 AI 历史原始文件 | AI 历史中 **D** | AI 历史中 **D** |
| 把选中的 AI 历史记录导出为 Markdown | AI 历史中 **M** | AI 历史中 **M** |
| 把选中的 AI 历史记录附加到 Copilot | AI 历史中 **A** | AI 历史中 **A** |
| 刷新本地 AI 历史扫描 | 本地 AI 历史中 **R** | 本地 AI 历史中 **R** |
| 立即运行记忆摘要（Memory Digest） | 记忆中心中 **D** | 记忆中心中 **D** |
| 开关某个记忆来源 | 记忆中心 → 来源设置中 **Space** | 记忆中心 → 来源设置中 **Space** |
| 编辑 AI 聊天输入光标 | Left/Right/Home/End/Delete/Backspace | Left/Right/Home/End/Delete/Backspace |
| 停止进行中的 AI 聊天或智能体请求 | 工作时在 AI 聊天中按 **Esc** | 工作时在 AI 聊天中按 **Esc** |
| 把排队的 follow-up 立即送进对话 | 在 Queued Prompts 上按 **Enter** | 在 Queued Prompts 上按 **Enter** |
| 把排队的 follow-up 取回输入框编辑 | 在 Queued Prompts 上按 **Esc** | 在 Queued Prompts 上按 **Esc** |
| 复制选区（右键） | 右键点击选区 | 右键点击选区 |
| 粘贴文本 | **Ctrl+V**；剪贴板没有图片时，**Ctrl+Shift+V** 也会粘贴文本 | **Cmd+V**；剪贴板没有图片时，**Cmd+Shift+V** 也会粘贴文本 |
| 粘贴剪贴板图片 | **Ctrl+Shift+V** | **Cmd+Shift+V** |
| 把焦点移到相邻面板 | **Alt** + 方向键 | **Opt** + 方向键 |
| 按编号聚焦面板 1–9 | **Ctrl+1**–**9** | **Cmd+1**–**9** |
| 聚焦上一个面板（循环） | **Ctrl+Shift+[** | **Cmd+Shift+[** |
| 聚焦下一个面板（循环） | **Ctrl+Shift+]** | **Cmd+Shift+]** |
| 均分分屏尺寸 | **Ctrl+Shift+Z** | **Cmd+Shift+Z** |
| 切换分屏布局（左右 ↔ 上下） | **Ctrl+Shift+L** | **Cmd+Shift+L** |
| 下一个标签页 | **Ctrl+Tab** | **Ctrl+Tab** |
| 上一个标签页 | **Ctrl+Shift+Tab** | **Ctrl+Shift+Tab** |
| 切换到标签页 1–9 | **Alt+1**–**9** | **Opt+1**–**9** |
| 打开可视化设置 | **Ctrl+,** | **Cmd+,** |

在命令面板选择 **开 / 关 SSH 延迟显示**，可在标题栏持续查看当前 SSH 服务器的
Ping 往返延迟（毫秒），每 5 秒刷新；命令右侧也会显示读数或开关状态，
标题栏太窄时可重新打开命令面板查看完整读数。
切换会话或分屏焦点后，会改为测量对应的 SSH 主机；再次执行命令即可停止。
`RTT …` 表示首次测量中，`RTT —` 表示无响应或无法探测。该功能测量直连主机的
ICMP 延迟，服务器禁用 Ping 或会话经过 `ProxyJump` 时无法提供数值。
开关仅对当前窗口生效，默认关闭；需要通过 WispTerm 启动的 SSH 会话元数据，
切换到本地会话时隐藏读数。

应用级默认组合键定义在 [`src/keybind.zig`](src/keybind.zig)，可在配置文件中用重复的
`keybind = ...` 行重新映射。一些模态/编辑器局部按键仍由获得焦点的浮层优先处理
（命令中心导航、会话启动器编辑、AI 聊天输入等）。

重映射示例：

```text
keybind = alt+f10=toggle_command_palette
keybind = global:ctrl+backquote=toggle_quake
```

如果想清除全部默认绑定并从头重建，请在自定义绑定前加上 `keybind = clear`。要确认正在
运行的桌面版本，打开命令中心（Windows 上 `Ctrl+Shift+P`，macOS 上 `Cmd+Shift+P`），输入
`version` 并回车。也可以不用键盘打开命令中心：Windows 标题栏里 Copilot 按钮旁的放大镜按钮，
或 macOS 菜单栏的 **View › Open Command Center**。

> **macOS 修饰键映射：** 多数快捷键用 **Cmd** 代替 Ctrl、用 **Opt** 代替 Alt。有两个例外
> 保留 Ctrl 以避免与系统快捷键冲突：<kbd>Ctrl+&#96;</kbd>（Quake —— <kbd>Cmd+&#96;</kbd> 是系统窗口切换器）以及
> **Ctrl+Tab** / **Ctrl+Shift+Tab**（标签切换 —— `Cmd+Tab` 是系统应用切换器）。

在命令中心选择 **智能体会话（Agent Sessions）**，即可搜索当前窗口的活跃会话。
需要处理的会话排在最前面。用 ↑/↓ 选择，Enter 跳转到对应分屏，Esc 关闭列表。
按住 **Alt**（macOS 上为 **Option**）可在侧边栏显示标签页数字键帽，提示会跟随自定义数字快捷键。

**撤销关闭**（`undo_close`）可按从新到旧的顺序恢复当前窗口最近关闭的 16 个标签页或分屏。
恢复时会沿用保存的布局和工作目录并启动新的 Shell。关闭前的进程和终端输出无法恢复。
如果原分屏位置已不可用，将在新标签页中打开。由 tmux 管理的标签页不计入记录，关闭窗口会清空记录。

</details>

## 使用

<details>
<summary>命令行参数</summary>

在 Windows 上运行 `wispterm.exe`；在 macOS 上运行 `WispTerm.app/Contents/MacOS/WispTerm`
（或直接启动 `WispTerm.app` —— 传入 CLI 参数需要使用二进制路径）。

```bash
wispterm [options]

选项：
  --font, -f <name>            设置字体（默认：JetBrains Mono）
  --font-style <style>         字体字重（默认：regular）
                                可选：thin, extra-light, light, regular,
                                      medium, semi-bold, bold, extra-bold, black
  --cursor-style <style>       光标形状（默认：block）
                                可选：block, bar, underline, block_hollow
  --cursor-style-blink <bool>  启用光标闪烁（默认：true）
  --theme <path>               加载一个 Ghostty 主题文件
  --background-image <path>    渲染在终端背后的图片文件
  --background-opacity <0..1>  主题/单元格背景的不透明度（默认：1.0）
  --background-image-mode <m>  fill | fit | center | tile（默认：fill）
  --window-height <rows>       初始窗口高度（单位：行；默认：0=自动，最小：4）
  --window-width <cols>        初始窗口宽度（单位：列；默认：0=自动，最小：10）
  --quake-mode <bool>          启用 Quake 风格下拉模式（默认：false）
  --keybind <binding>          配置快捷键，例如 global:ctrl+backquote=toggle_quake
  --config <path>              使用此文件作为主配置
  --config-path <path>         --config 的别名
  --config-file <path>         包含另一个配置文件（前缀 ? 表示可选）
  --version, -v                打印 WispTerm 版本并退出
  --show-config-path           打印解析出的主配置路径
  --list-fonts                 列出可用的系统字体
  --list-themes                列出可用的主题
  --test-font-discovery        测试平台字体发现
  --help, -h                   显示帮助
```

配置文件细节见[配置](docs/configuration.md)。

</details>

<details>
<summary>AI 聊天 Markdown 导出</summary>

在活动的 AI 聊天或智能体标签页中，用 `Ctrl+Shift+P` 打开命令中心并运行：

- `Export AI Chat Markdown` —— 保存完整对话记录，包括思考过程、工具细节与用量元数据。
- `Export AI Chat Markdown Clean` —— 保存适合发布的 Markdown 文件，只含用户输入与最终的 AI 回答。

WispTerm 会弹出一个带 `.md` 文件名的保存对话框。保存后，保存路径会被复制到剪贴板。

</details>

<details>
<summary>用于下载与上传的 SSH 当前目录</summary>

仅当远程 shell 通过 OSC 7 报告其当前目录时，WispTerm 才能从 SSH 终端输出中下载一个相对
文件路径，并把拖入的文件上传到交互式 SSH shell 的当前目录。这与 Ghostty shell 集成所用的
终端约定相同。

如果缺少 OSC 7，辅助的 `ssh.exe` / `scp.exe` 命令会开启一个全新的 SSH 会话，通常看到的是
登录目录，而非你在交互式 shell 里 `cd` 进的目录。这种情况下 WispTerm 会显示
`SSH cwd unknown; click for setup`，而不是去猜 `~/file`。

把下面的某段加入远程 shell 的启动文件，然后开启一个新的 WispTerm SSH 会话。

Bash，加入 `~/.bashrc`：

```bash
__wispterm_report_cwd() {
  printf '\033]7;file://%s%s\a' "${HOSTNAME:-localhost}" "$PWD"
}
PROMPT_COMMAND="__wispterm_report_cwd${PROMPT_COMMAND:+;$PROMPT_COMMAND}"
```

Zsh，加入 `~/.zshrc`：

```zsh
__wispterm_report_cwd() {
  printf '\033]7;file://%s%s\a' "${HOST:-localhost}" "$PWD"
}
autoload -Uz add-zsh-hook
add-zsh-hook chpwd __wispterm_report_cwd
add-zsh-hook precmd __wispterm_report_cwd
```

Fish，加入 `~/.config/fish/config.fish`：

```fish
function __wispterm_report_cwd --on-variable PWD
    printf '\e]7;file://%s%s\a' (hostname) (string escape --style=url $PWD)
end
__wispterm_report_cwd
```

</details>

## 构建

请使用 **Zig 0.17.1**。依赖、测试和打包步骤见[开发指南](docs/development.md)。

<details>
<summary>Windows 与 macOS 构建命令</summary>

Windows（PowerShell）：

```powershell
zig build                 # 开发用 Debug 构建
zig build -Doptimize=fast # 用于分发的优化构建
```

macOS（构建需要 macOS 13+ 与 Zig 0.17.1；构建出的应用也可在 macOS 12 上运行，属尽力支持）：

```bash
zig build macos-app -Dtarget=aarch64-macos   # Apple Silicon 的 .app 包（Intel 用 x86_64-macos）
open zig-out/bin/WispTerm.app                  # 启动构建好的应用
```

</details>

<details>
<summary>架构</summary>

[![WispTerm 架构图](docs/assets/wispterm-architecture.svg)](docs/assets/wispterm-architecture.svg)

WispTerm 沿用 [Ghostty 的核心与运行时分离设计](https://github.com/ghostty-org/ghostty/blob/main/src/apprt.zig)。各平台负责窗口和事件，共享的 Zig 代码管理工作区与会话。libghostty-vt 负责 VT 解析和终端状态，WispTerm 负责渲染与工作区功能。详见[架构文档](docs/architecture.md)。

</details>

<details>
<summary>版本</summary>

桌面应用版本来自仓库根目录的 `build.zig.zon`（当前为 `1.52.0`），也是
`wispterm --version`、release notes、桌面发布包和命令中心 `Version` 条目使用的版本。

`remote/` 下的 WispTerm Remote 网页控制台/中继有独立的 npm/web 版本（当前为
`0.32.0`）。除非某次发布明确包含 `remote/` 变更，桌面版本发布不要求同步提升 Remote
版本。

</details>

## 致谢

WispTerm 基于 [arya-s/phantty](https://github.com/arya-s/phantty) 的 Zig 和 Windows 终端核心开发，使用 [Ghostty](https://github.com/ghostty-org/ghostty) 实现终端模拟，通过 [stb_image](https://github.com/nothings/stb) 解码图片。

[MIT 许可证](LICENSE) · [Zenodo](https://doi.org/10.5281/zenodo.20660541)

<details>
<summary>引用与致谢模板</summary>

Xu, Z.-G. (2026). *WispTerm* (Version 1.52.0) [Computer software]. Zenodo.
https://doi.org/10.5281/zenodo.20660541

可直接复制的致谢模板：

```text
我们在生命科学数据分析中使用 WispTerm 作为计算环境的一部分，用于远程计算流程、
可重复的命令行处理，以及相关文献与分析代码的整理。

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
