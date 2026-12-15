# WispTerm 生信入门 · 给生物学家的终端课

**[打开 B 站 12 期合集](https://space.bilibili.com/249108235/lists/9810425?type=season)** · [下载练习数据前先看说明](demo-data/rnaseq-demo/) · [下载 WispTerm](https://github.com/xuzhougeng/wispterm/releases/latest)

日常开发和办公可以直接看 [wispterm实用技巧](https://space.bilibili.com/249108235/lists/8423637?type=season)。前 5 期有[配套练习和分镜](tips/)，无需生信背景。后面保留了 3 条原有视频。

第一次用终端，先从 E01 打开一张火山图。没有服务器可以接着看 E05，练习分屏和保存布局。
有实验室服务器就按 E02–E04 做一次登录、传文件和断线实验，再用 E06 打开 JupyterLab。
要用 AI 先看 E07，E09 的模拟项目和对话还能用来跟练 E10、E11。

每期 **5–10 分钟**，讲完一个可以自己验证的任务。按功能查用法请看[官网教程](../docs/tutorial.zh.html)。
制作新一期请看 [PRODUCTION.md](PRODUCTION.md) 和[模板](_template/)。

## 讲给谁听

教程里反复出现的三个人物，选题和措辞都对着他们写。

| 人物 | 现状 | 最想解决的事 |
| --- | --- | --- |
| **小林**，湿实验研究生 | Windows 笔记本，课题组有一台 Linux 服务器。公司刚把 RNA-seq 数据传回来，没用过命令行，装了 Xshell 和 Xftp 但只会照着师兄的笔记敲 | 连上服务器、把数据传上去、跑完能看到图 |
| **阿哲**，生信方向博士生 | 每天在服务器和集群上跑流程，用 tmux、conda、Jupyter，开始用 Claude Code / Codex | 少切窗口、长任务不掉线、让 AI 接手重复劳动 |
| **周老师**，PI / 平台负责人 | 管着服务器，带着一批新生 | 新生能照着视频自己上手，分析过程留得下记录 |

第一、二季主要对着小林讲，第三季对着阿哲讲，第四季的案例三个人都能用。

## 设计原则

1. **一期只做成一件事。** 标题就是观众学完能做到的事，例如"连上课题组服务器"，而不是"SSH 功能介绍"。
2. **先解决老问题，再讲新能力。** 第一季完全不需要 AI 和 API Key：连接、传文件、看图、任务不掉线，
   这些是小林今天就卡住的地方。AI 放到第二季。
3. **全程用同一个演示项目。** [demo-data/rnaseq-demo/](demo-data/rnaseq-demo/) 是一个模拟的拟南芥热胁迫 RNA-seq 项目，
   有 fastq、表达矩阵、差异基因表、火山图和 PDF。观众可以下载下来跟着做，每期的截图也从它出发。
4. **截图来自真实操作。** 在隔离的演示环境里边操作边截图，不合成、不修图，不出现真实服务器和密钥。
5. **Windows 在前，macOS 在后。** 观众多数用 Windows。快捷键先写 Windows，再在括号里写 macOS。
6. **每一步都写"看到什么算成功"。** 新手最怕不知道自己做对了没有。

## 课程路线

按期号排列，时长取自 B 站播放器，共 **12 期 · 1 小时 10 分 09 秒**。点击标题看视频，图文中有可复制的命令和练习答案。视频使用 WispTerm 1.48.0 的 macOS 演示画面和 MiniMax 合成旁白，Windows 快捷键写在前面。📝 表示后续选题。

### 第一季 · 终端入门

| 期号 | 视频 | 时长 | 跟练目标 | 配套材料 |
| --- | --- | --- | --- | --- |
| E01 | [从安装到点开第一张火山图](https://www.bilibili.com/video/BV18sUAzYEJt/) | 06:25 | 在图和表里找到同一个基因，翻到报告第二页 | [图文](s1-basics/01-first-look/) · [分镜](s1-basics/01-first-look/script.md) · [投稿](s1-basics/01-first-look/publish.md) |
| E02 | [第一次连实验室服务器，怎么知道连对了](https://www.bilibili.com/video/BV1iZUNzUEMZ/) | 05:41 | 用 `hostname` 和 `pwd` 确认机器与目录 | [图文](s1-basics/02-connect-server/) · [分镜](s1-basics/02-connect-server/script.md) · [投稿](s1-basics/02-connect-server/publish.md) |
| E03 | [服务器上的图怎么预览、下载和回传](https://www.bilibili.com/video/BV1LZUNzUEEX/) | 05:43 | 预览报告，下载图片，再上传一份样本表 | [图文](s1-basics/03-transfer-files/) · [分镜](s1-basics/03-transfer-files/script.md) · [投稿](s1-basics/03-transfer-files/publish.md) |
| E04 | [用 tmux 验证断线后任务还在跑](https://www.bilibili.com/video/BV1joUNzJEG3/) | 05:47 | 接回练习会话，找到离开期间的时间戳 | [图文](s1-basics/04-keep-running/) · [分镜](s1-basics/04-keep-running/script.md) · [投稿](s1-basics/04-keep-running/publish.md) |
| E05 | [把脚本、结果和进度摆在同一屏](https://www.bilibili.com/video/BV1joUNzJEwY/) | 06:16 | 恢复三块面板，逐个检查工作目录 | [图文](s1-basics/05-workbench/) · [分镜](s1-basics/05-workbench/script.md) · [投稿](s1-basics/05-workbench/publish.md) |
| E06 | [本机打开远程 JupyterLab](https://www.bilibili.com/video/BV1joUNzJEUg/) | 05:54 | 让本机 8900 连到远程 8899，打开项目表格 | [图文](s1-basics/06-jupyter-forward/) · [分镜](s1-basics/06-jupyter-forward/script.md) · [投稿](s1-basics/06-jupyter-forward/publish.md) |

### 第二季 · AI 副驾

| 期号 | 视频 | 时长 | 跟练目标 | 配套材料 |
| --- | --- | --- | --- | --- |
| E07 | [配好终端 AI，发出第一个问题](https://www.bilibili.com/video/BV1ioUNzJEhe/) | 05:49 | 用不读文件的问题测试模型服务 | [图文](s2-ai/07-setup-ai/) · [分镜](s2-ai/07-setup-ai/script.md) · [投稿](s2-ai/07-setup-ai/publish.md) |
| E08 | [看不懂 R 报错？选中两行问副驾](https://www.bilibili.com/video/BV1VcUKz2EoF/) | 05:31 | 用两行示例区分已知事实和待确认项 | [图文](s2-ai/08-ask-copilot/) · [分镜](s2-ai/08-ask-copilot/script.md) · [投稿](s2-ai/08-ask-copilot/publish.md) |
| E09 | [让 Agent 统计样本，先审再写](https://www.bilibili.com/video/BV1ecUKz2EkV/) | 05:47 | 审核路径，再独立核对 6 个模拟样本 | [图文](s2-ai/09-agent-qc/) · [分镜](s2-ai/09-agent-qc/script.md) · [投稿](s2-ai/09-agent-qc/publish.md) |
| E10 | [找回对话，让 AI 记住项目约定](https://www.bilibili.com/video/BV15cUKzmEaF/) | 05:25 | 用新对话验证记忆，检查生效范围 | [图文](s2-ai/10-history-memory/) · [分镜](s2-ai/10-history-memory/script.md) · [投稿](s2-ai/10-history-memory/publish.md) |
| E11 | [把做过的流程存成可复用的技能](https://www.bilibili.com/video/BV1VcUKz1EQj/) | 05:53 | 换一个目录，只看技能生成的计划 | [图文](s2-ai/11-distill-skill/) · [分镜](s2-ai/11-distill-skill/script.md) · [投稿](s2-ai/11-distill-skill/publish.md) |
| E12 | [用 PubMed 核对论文编号](https://www.bilibili.com/video/BV15cUKz2EVB/) | 05:58 | 逐条核对题名、年份和摘要能支持的结论 | [图文](s2-ai/12-pubmed/) · [分镜](s2-ai/12-pubmed/script.md) · [投稿](s2-ai/12-pubmed/publish.md) |

### 第三季 进阶篇：多个 Agent 与远程协作

| 期 | 标题 | 阿哲遇到的问题 | 用到的功能 | 环境 | 状态 |
| --- | --- | --- | --- | --- | --- |
| E13 | 在 WispTerm 里用 Claude Code 和 Codex | 开了五六个 Agent，不知道哪个在等我 | AI 历史浏览与恢复、智能体会话列表、`wisptermctl skill setup`、完成与待确认通知（`wispterm-notify-setup` 技能）、Program Resume | 本机 + 外部 Agent | 📝 |
| E14 | 长任务跑完叫我 | 比对跑三小时，隔一会儿就去看一眼 | `/loop` 定时检查、`wisptermctl` 运行任务并取回退出码、任务状态上报 | 演示服务器 + AI | 📝 |
| E15 | 离开工位也能看进度 | 人在细胞间，想知道任务跑到哪了 | WispTerm Remote 手机访问、微信 / 飞书直连 | 本机 + 手机 | 📝 |
| E16 | 给 Agent 接上更多工具 | 想让 AI 直接查数据库、操作别的软件 | MCP 服务器、ACP 外部 Agent | 本机 + AI | 📝 |
| E17 | 实验室和宿舍用同一套环境 | 换台电脑，服务器列表和对话历史都没了 | 加密同步（WebDAV / 同步文件夹）、密码库 | 两台电脑 | 📝 |

### 第四季 实战案例：每期一个完整的生物学问题

案例期不再逐个讲功能，而是把前三季的东西串起来做完一件事。持续更新，欢迎从评论区选题。

| 期 | 标题 | 串起来的能力 | 状态 |
| --- | --- | --- | --- |
| C01 | RNA-seq 差异表达：从原始数据到火山图 | SSH、tmux、Agent、预览、导出记录 | 📝 |
| C02 | 用 TBtools 技能做一次基因家族分析 | 技能、Agent、表格与图片预览 | 📝 |
| C03 | 单细胞分析：服务器上跑，本机看图 | 端口转发、Jupyter、预览 | 📝 |
| C04 | 在集群上提交并盯住 Slurm 作业 | SSH、`/loop`、通知 | 📝 |
| C05 | 复现一篇论文里的一张图 | PubMed、Agent、预览、沉淀技能 | 📝 |

选题池（还没排期）：变异检测流程、宏基因组物种注释、批量下载 SRA 数据、用 Agent 整理实验室服务器环境、
给新生的服务器使用规范。

## 目录结构

```
tutorials/
├── README.md            课程地图（本文件）
├── PRODUCTION.md        制作规范：流程、截图、写作、视频、发布
├── _template/           新一期的模板
├── tools/               演示环境与演示数据的脚本
├── demo-data/           所有期共用的模拟数据
│   └── rnaseq-demo/
├── s2-ai/               第二季
└── s1-basics/           第一季
    └── 01-first-look/
        ├── README.md    图文教程（也是视频的文字版）
        ├── script.md    口播稿与分镜
        ├── publish.md   B 站标题、简介、分章、标签
        └── images/      本期截图
```

## 跟着教程动手

教程里用到的演示项目在 [demo-data/rnaseq-demo/](demo-data/rnaseq-demo/)，全部是模拟数据，不到 300 KB。
把这个文件夹下载到自己电脑（或服务器）上，就可以和视频里做一样的操作。
