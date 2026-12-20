# WispTerm documentation

[Download WispTerm](https://github.com/xuzhougeng/wispterm/releases/latest) · [中文图文教程](https://xuzhougeng.github.io/wispterm/tutorials/) · [FAQ](faq.md) · [Known issues](../KNOWN_ISSUES.md)

## Using WispTerm

| Task | Start here |
| --- | --- |
| Configure a terminal | [Configuration and keybindings](configuration.md) · [Tabs, splits and panels](tabs-panels.md) |
| Inspect files and output | [File explorer and previews](file-explorer.md) · [Images, PDFs and shaders](media.md) |
| Work across computers | [SSH forwarding](port-forwarding.md) · [Encrypted sync](sync.md) · [Remote console](../remote/README.md) · [Control another device](agent-control.md#control-another-device) |
| Connect a model | [Copilot, skills and transcripts](ai-agent.md) · [Magpie](magpie.md) |
| Automate a workspace | [wisptermctl](agent-control.md) · [Claude Code and Codex hooks](agent-control.md#claude-code-and-codex-integration) · [Program Resume](agent-control.md#program-resume) |
| Set up or troubleshoot Windows | [Explorer context menu](windows-context-menu.md) · [Diagnostic build](windows-debug-build.md) |

Example files for local configuration include [agent access rules](agent-access.local.example) and [MCP servers](mcp.json.example).

## Developing WispTerm

Start with [building, testing and packaging](development.md). For changes that cross the terminal and native window boundary, read the [host contract](architecture.md) and [architecture diagram](assets/wispterm-architecture.svg).

- **Code organization** — [Source layout](source-layout.md) · [Decoupling guide](decoupling-guide.md) · [Roadmap](../ROADMAP.md)
- **Windows graphics** — [D3D11 migration history](platform/windows/native-d3d11-roadmap.md) · [Default renderer criteria](platform/windows/native-d3d11-default-gate.md) · [Environment matrix](platform/windows/native-d3d11-environment-matrix.md)
- **macOS** — [编译和调试排障](platform/macos/build-troubleshooting.md) · [AppKit 与 Metal 开发经验](platform/macos/ui-lessons.md)
- **Integration protocols** — [Device control](protocols/device-control.md) · [飞书长连接协议笔记](protocols/feishu-longconn.md)

## Website

[Site maintenance](site-maintenance.md) covers local preview, GitHub Pages, the Cloudflare Worker and download mirrors.

| Source | Purpose |
| --- | --- |
| [English](index.html) · [中文](zh.html) | Landing pages |
| [教程首页](tutorials/index.html) · [远程控制教程](tutorials/remote-control.html) · [使用手册](tutorial.zh.html) | Chinese tutorial index, illustrated articles and the feature walkthrough |
| [Copilot](ai.html) · [中文](ai.zh.html) · [Use cases](use-cases.html) · [中文案例](use-cases.zh.html) | Model setup and examples |
| [Theme gallery](themes.html) · [Shared styles](style.css) · [Theme switcher](theme.js) | Appearance and navigation |
| [Assets](assets/) · [Screenshot notes](assets/tutorial/README.md) | Artwork, diagrams and captures |
| [Worker](src/) · [Build scripts](scripts/) · [Tests](test/) | Hosting and verification |

## Historical designs and plans

The [v1.49.0 snapshot](https://github.com/xuzhougeng/wispterm/tree/v1.49.0/docs/superpowers) preserves the original [design specifications](https://github.com/xuzhougeng/wispterm/tree/v1.49.0/docs/superpowers/specs), [implementation plans](https://github.com/xuzhougeng/wispterm/tree/v1.49.0/docs/superpowers/plans) and handoff notes for tmux and WeChat. They describe work at the time it was planned. Check the guides above for current behavior.

To read an archived file without changing your checkout, use `git show v1.49.0:docs/superpowers/tmux-resume.md`.
