# E01 从安装到点开第一张火山图

> **这一期解决什么**：第一次打开终端，面对一个黑窗口不知道从哪下手。
> **学完能做到**：装好 WispTerm，知道三个常用入口在哪，在终端里点一下文件路径就能看到火山图和差异基因表。
> **需要准备**：一台 Windows 或 macOS 电脑。不需要服务器，不需要 AI，不需要会命令行。
> **视频**　[第 1 期 · 05:25](https://www.bilibili.com/video/BV18sUAzYEJt/) · [完整合集](https://space.bilibili.com/249108235/lists/9810425?type=season) · [跟练分镜](script.md)

快捷键先写 Windows，括号里是 macOS。截图来自 macOS。Windows 请选 PowerShell 对应的命令。

先给自己留一道题。稍后打开的火山图和差异表里，你能找到同一个基因吗？

## 0. 准备：安装 WispTerm，下载演示项目

**安装**。到 [Releases 页面](https://github.com/xuzhougeng/wispterm/releases/latest) 下载：

| 系统 | 下载哪个 | 怎么装 |
| --- | --- | --- |
| Windows | `wispterm-windows-setup-*.exe` | 双击安装，不需要管理员权限，装完在开始菜单里 |
| Windows（不想安装） | `wispterm-windows-portable-*.zip` | 解压到任意文件夹，运行 `wispterm.exe` |
| macOS | Apple Silicon 或 Intel 的 `.dmg` | 打开后把 WispTerm 拖进"应用程序" |

**演示项目**。整个系列都用同一个模拟的 RNA-seq 项目 `rnaseq-demo`：拟南芥，对照和热处理各 3 个重复。
数据全部是模拟的，只用来练习。在 [仓库主页](https://github.com/xuzhougeng/wispterm) 点 **Code → Download ZIP**，
解压后找到 `tutorials/demo-data/rnaseq-demo` 这个文件夹，把它整个复制到你的用户主目录下：
Windows 是 `C:\Users\你的用户名`，macOS 是 `/Users/你的用户名`。

## 1. 打开终端，进到项目里

打开 WispTerm，你会看到一个带提示符的窗口，这就是终端：你输入一行命令，按回车，它把结果打印出来。

先用 `cd`（change directory，切换目录）进入演示项目，再用 `ls` 列出里面有什么。每输入一行按一次回车：

```bash
cd ~/rnaseq-demo
ls
```

`~` 代表你的用户主目录，所以 `~/rnaseq-demo` 就是刚才复制过去的那个文件夹。
进去之后提示符里会多出 `rnaseq-demo`，表示你现在"站"在这个目录里。

![图 1：在演示项目里执行 ls，列出 data、README.md、results、scripts](images/01-first-launch.jpg)

**看到什么算成功**：终端打印出 `data`、`README.md`、`results`、`scripts` 四个名字。
Windows 的 PowerShell 会多显示修改时间和大小几列，内容是一样的。

这四样东西是一个分析项目的常见布局：`data` 放原始数据，`scripts` 放分析脚本，`results` 放结果，`README.md` 是项目说明。

## 2. 看一眼测序数据

fastq 是测序仪输出的原始序列文件，每 4 行记录一条 read：名字、碱基序列、一个加号、每个碱基的质量值。
看一个文件的前 4 行，也就是第一条 read：

macOS / Linux / WSL：

```bash
head -4 data/fastq/ctrl_rep1.fastq
```

Windows PowerShell：

```powershell
Get-Content data\fastq\ctrl_rep1.fastq -Head 4
```

项目里还有一个现成的小脚本，统计每个样本有多少条 reads（需要 bash，Windows 上在 WSL 或 Git Bash 里运行，没有就先跳过）：

```bash
bash scripts/01_fastq_stats.sh
```

![图 2：第一条 read 的 4 行内容，以及 6 个样本的 reads 数统计](images/02-first-commands.jpg)

**看到什么算成功**：先打印出以 `@ctrl_rep1.1` 开头的 4 行，脚本再打印出一张 6 行的表，每个样本 40 条 reads。
真实数据每个样本有几千万条，这里只留了 40 条方便练习。

## 3. 第一个入口：命令中心

WispTerm 的功能很多，不需要记菜单在哪。按 `Ctrl+Shift+P`（macOS：`Cmd+Shift+P`）打开**命令中心**，
所有功能都列在这里，右边一列是对应的快捷键。

![图 3：命令中心，列出新建会话、新建副驾、分屏等命令和快捷键](images/03-command-center.jpg)

直接打字就能筛选。输入 `version`：

![图 4：输入 version 后只剩版本相关的三条，右侧显示当前版本号](images/04-command-center-filter.jpg)

用 `↑` `↓` 选择，回车执行，`Esc` 关闭。

**看到什么算成功**：输入 `version` 后列表只剩三条，第一条**版本**的右侧显示你安装的版本号。

以后教程里说"在命令中心运行某某"，都是这个操作：打开命令中心，输入名字，回车。

## 4. 第二个入口：新建会话

按 `Ctrl+Shift+T`（macOS：`Cmd+Shift+T`）打开**新建会话**。鼠标移到标签栏上会出现 `+` 按钮，点它也一样。

![图 5：新建会话列表：本地 Shell、SSH、tmux、副驾、会话、端口转发、记忆中心、设置](images/05-new-session.jpg)

这个列表就是"我接下来要在哪干活"：

| 条目 | 用来做什么 | 哪一期讲 |
| --- | --- | --- |
| 第一行（本机的 Shell；Windows 上是 PowerShell、WSL 等） | 再开一个本机终端 | 本期 |
| **SSH** | 连接课题组服务器 | E02 |
| **tmux** | 接回服务器上还在跑的任务 | E04 |
| **副驾** | 打开 AI 助手 | E07 |
| **会话** | 浏览 Codex、Claude Code 等工具的历史对话 | E13 |
| **端口转发** | 在本机打开服务器上的 Jupyter | E06 |
| **记忆中心** | 查看 AI 记住的项目约定 | E10 |
| **设置** | 界面语言、字体、主题 | 本期 |

现在先按 `Esc` 关掉它。

**看到什么算成功**：列表里能看到 **SSH**、**tmux**、**副驾**、**设置**这几项。

## 5. 点一下路径，直接看图和表

这是做数据分析时最常用的一个动作。先列出结果文件：

macOS / Linux / WSL：

```bash
ls results/*
```

Windows PowerShell：

```powershell
Resolve-Path results\* -Relative
```

终端会打印出 4 个文件路径。按住 `Ctrl`（macOS：`Cmd`），用鼠标点击 `results/volcano.png`：

![跟练版 · 点击火山图路径](images/06-lesson.jpg)

火山图直接出现在右边。不用打开文件管理器，也不用换软件。在图上滚动鼠标滚轮可以放大缩小，放大后按住拖动可以平移。

再按住 `Ctrl`（`Cmd`）点击 `results/deg.csv`：

![跟练版 · 在图下对照差异表](images/07-lesson.jpg)

差异基因表以表格形式排在火山图下面。图片、表格、PDF、Markdown 各占一个面板，可以同时留在屏幕上对照着看。
格子里的内容显示不全时，把鼠标停在上面会弹出完整内容；拖动预览面板的左边缘可以把它拉宽。

**看到什么算成功**：右侧上方是火山图，下方是表头为 `gene_id`、`symbol`、`baseMean` 的表格，
第一行是 `HSFA2`。

关闭某个预览：先点一下那个面板，再按 `Ctrl+Shift+W`（macOS：`Cmd+W`）。

## 6. 第三个入口：文件浏览器

不想敲 `ls` 也可以。按 `Ctrl+Shift+Alt+E`（macOS：`Cmd+Shift+Opt+E`）打开**文件浏览器**，它出现在窗口最右侧的 **Files** 标签下，显示终端当前所在的目录。

![跟练版 · 展开 results 目录](images/08-lesson.jpg)

单击文件夹展开，双击文件预览，效果和上一步按住 `Ctrl` 点击路径一样。再按一次快捷键收起。
也可以在终端运行 `ls results`。命令列出来的和文件浏览器里看到的是同一批文件，两种方式随你习惯。

**看到什么算成功**：右侧出现 **Files** 面板，展开 `results` 后能看到 `counts.tsv`、`deg.csv`、`figures.pdf`、`volcano.png`。

回到开头的问题。图上标出的 `HSFA2` 也在表格第一行。图与表都来自同一份模拟数据。

## 7. 改成顺手的样子：设置

按 `Ctrl+,`（macOS：`Cmd+,`）打开**设置**，它会开在一个新标签页里。

![图 9：设置页的常规分类，包含新标签页 Shell、语言、启动时恢复标签页等选项](images/09-settings.jpg)

- **常规 → 语言**：界面是英文的话在这里改成**简体中文**，重启后生效。
- **外观**：换主题、调字号。看着费眼就把字调大。
- `↑` `↓` 移动，`←` `→` 调整，改动自动保存。

**看到什么算成功**：**语言**一行右侧显示**简体中文**。

设置页是一个标签页，看完按 `Ctrl+Shift+W`（macOS：`Cmd+W`）关掉，或者点左侧标签栏的第一个标签回到终端。

## 回顾

- **命令中心** `Ctrl+Shift+P`（`Cmd+Shift+P`）：找不到功能就来这里搜。
- **新建会话** `Ctrl+Shift+T`（`Cmd+Shift+T`）：选择接下来在哪干活。
- **文件浏览器** `Ctrl+Shift+Alt+E`（`Cmd+Shift+Opt+E`）：看当前目录里有什么。
- 按住 `Ctrl`（`Cmd`）点击终端里的文件路径，图片、表格、PDF、Markdown 直接在旁边预览。

## 练习

1. 按住 `Ctrl`（`Cmd`）点击 `results/figures.pdf`，点一下 PDF 预览面板，按 `PageDown` 翻到第 2 页。第 2 页是什么图？
2. 在文件浏览器里双击 `README.md`，找到差异基因的筛选阈值是多少。

答案：第 2 页是样本相关性热图；阈值是 `padj < 0.05` 且 `|log2FoldChange| >= 1`。

## 常见问题

**现象**：Windows 上第一次打开是黑屏，或者界面显示不正常。
**处理**：换用 `wispterm-windows-portable-opengl-*.zip` 这个兜底包。

**现象**：按住 `Ctrl` 点击路径没有反应。
**处理**：确认点的是带文件夹的完整路径（`results/volcano.png`），并且终端当前就在项目目录里。
也可以直接在文件浏览器里双击文件。

**现象**：界面是英文。
**处理**：打开设置，在 General → Language 里选简体中文，然后重启 WispTerm。

## 下一期

E02：连上课题组服务器。把主机、用户名、端口存成一个配置，以后一个回车就能登录。

---

本页标为「跟练版」的画面取自成片。它们用原始操作局部和讲解卡展示步骤，避开账号、路径和凭据。以下记录说明原始截图的来源。

**制作信息**：WispTerm 1.48.0 · macOS · 2026-12-14 · 截图由 Claude Computer Use 在隔离的演示环境
（`tutorials/tools/demo-env.sh`）中实际操作截取，未合成、未修图，原始尺寸 1456×827。
Windows PowerShell 的两条等价命令（`Get-Content -Head`、`Resolve-Path -Relative`）以及点击它们输出的路径，
没有在这次制作中实机验证，在 Windows 上录制前请先走一遍。
