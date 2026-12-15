# E05 把脚本、结果和进度摆在同一屏

> **这一期解决什么**：一个窗口看脚本、一个窗口跑命令、一个窗口盯进度，来回切换找不到地方。
> **学完能做到**：在一个标签页里分出三个面板，按需要调整布局和主题，把这套布局存成 Recipe，下次一键恢复。
> **需要准备**：WispTerm 和演示项目 `rnaseq-demo`（见 [E01](../01-first-look/)）。不需要服务器和 AI。
> **视频**　[第 5 期 · 05:18](https://www.bilibili.com/video/BV1joUNzJEwY/) · [完整合集](https://space.bilibili.com/249108235/lists/9810425?type=season) · [跟练分镜](script.md)

快捷键先写 Windows，括号里是 macOS。下面每个操作都可以在命令中心（`Ctrl+Shift+P`，macOS：`Cmd+Shift+P`）里输入名字找到，记不住快捷键也没关系。

![本期最后的样子：左边看脚本，右上跑命令，右下盯进度](images/03-three-panes.jpg)

## 1. 先认识标签页和面板

WispTerm 里有两层：

- **标签页**：左侧 **Tabs** 栏里的一行就是一个标签页，适合把不相干的工作分开，比如"RNA-seq 分析"和"写论文"。
- **面板**：一个标签页可以切成几块，每块是一个独立的终端，适合把相关的东西放在一起看。

左侧标签栏可以用 `Ctrl+Shift+B`（macOS：`Cmd+Shift+B`）打开或收起。

## 2. 给面板起个名字

双击左侧标签栏里的标题，输入新名字，回车确认，`Esc` 取消。

![图 1：当前面板改名为 RNA-seq，标签栏和窗口标题都跟着变](images/01-tab-name.jpg)

**看到什么算成功**：标签栏和窗口顶部都显示你起的名字。

名字记在**当前面板**上：分屏之后，标签栏显示的是你正在操作的那个面板的名字。点到别的面板，名字会跟着变。

## 3. 向右分屏：左边看脚本，右边跑命令

在左边先把要用的脚本打出来：

```bash
cat scripts/plot_volcano.R
```

然后按 `Ctrl+Shift++`（macOS：`Cmd+Shift++`）**向右分屏**。右边出现新终端。用 `pwd` 确认位置。没有 R 可以只运行 `ls results`。重新绘图会覆盖同名结果，请在练习副本中运行。

```bash
Rscript scripts/plot_volcano.R
```

![图 2：左边是绘图脚本的内容，右边运行脚本并打印出两行结果](images/02-split-right.jpg)

**看到什么算成功**：窗口分成左右两块，右边打印出 `已写出 results/volcano.png` 和 `已写出 results/figures.pdf`。

这个脚本用的是 R。没装 R 的话，右边换成任何命令都可以，比如 `ls results`。

## 4. 向下分屏：再开一块盯进度

先点一下右边的面板，再按 `Ctrl+Shift+-`（macOS：`Cmd+Shift+-`）**向下分屏**。在新面板里模拟逐个处理样本。只选与你的 Shell 对应的一段。

**Windows PowerShell**

```powershell
foreach ($f in (Get-ChildItem data/fastq/*.fastq)) {
    $f.Name
    Start-Sleep -Seconds 2
}
```

**Bash 或 zsh**

```bash
for f in data/fastq/*.fastq; do echo "[$(date +%T)] QC $(basename $f) ... ok"; sleep 2; done
```

它每两秒打印一行，假装在处理一个样本。真实分析里，这一块通常用来看比对或质控的日志。

![图 3：三块面板：左边脚本，右上运行结果，右下每两秒多一行的进度](images/03-three-panes.jpg)

**看到什么算成功**：右边上下各一块，下面那块逐行打印出 6 个样本。

用鼠标点哪块，哪块就是当前面板。也可以用键盘切换：

| 操作 | Windows / Linux | macOS |
| --- | --- | --- |
| 移到相邻面板 | `Alt` + 方向键 | `Opt` + 方向键 |
| 按编号跳到第 N 个面板 | `Ctrl+1` … `Ctrl+9` | `Cmd+1` … `Cmd+9` |
| 上一个 / 下一个面板 | `Ctrl+Shift+[` / `Ctrl+Shift+]` | `Cmd+Shift+[` / `Cmd+Shift+]` |
| 整个窗口最大化 / 还原 | `Alt+Enter` | `Opt+Enter` |

## 5. 调整布局

在命令中心输入"分屏"，能看到所有和布局有关的命令，右边是快捷键：

![图 4：命令中心里搜"分屏"，列出向右、向下、向左、向上分屏、切换分屏方向、均分面板等命令](images/04-split-commands.jpg)

最常用的三个：

- **切换分屏方向** `Ctrl+Shift+L`（macOS：`Cmd+Shift+L`）：当前面板和它的邻居，上下排列变左右排列，再按一次变回来。
- **均分面板** `Ctrl+Shift+Z`（macOS：`Cmd+Shift+Z`）：所有面板恢复成一样大。
- 拖动面板之间的分隔线，自由调整大小。

![图 5：切换分屏方向后，右边原来上下排列的两块变成左右并排](images/05-transpose.jpg)

**看到什么算成功**：在右下面板里执行**切换分屏方向**，右边两块从上下排列变成左右并排。

另外两个鼠标操作：按住 `Alt`（macOS：`Opt`）把一个面板拖到另一个面板上，两块内容互换；关闭当前面板用 `Ctrl+Shift+W`（macOS：`Cmd+W`）。

## 6. 换主题、调字号

**主题**：打开命令中心直接输入主题名字。比如投影或录屏时浅色更清楚，输入 `GitHub Light`：

![图 6：命令中心里输入 GitHub Light，列出三个浅色主题](images/06-theme-search.jpg)

选中 **GitHub Light Default**，回车：

![图 7：换成 GitHub Light Default 后的浅色工作台](images/07-theme-light.jpg)

**看到什么算成功**：整个窗口变成白底深字。想换回默认的深色主题，在命令中心输入 `Poimandres` 回车。

WispTerm 内置了 450 多套主题，可以在 [主题库](https://xuzhougeng.github.io/wispterm/themes.html) 里先挑好再来搜名字。

**字号**：`Ctrl++` 放大、`Ctrl+-` 缩小（macOS：`Cmd++` / `Cmd+-`），命令中心里也能搜"字号"。
想一直用某个字号，在设置（`Ctrl+,`，macOS：`Cmd+,`）的**外观**里改。

## 7. 把布局存成 Recipe

工作台搭好了，明天还想要同样的布局。打开命令中心，输入"保存工作区"，选 **保存工作区 Recipe**，起个名字回车：

![图 8：保存工作区 Recipe 的表单，名称填 rnaseq-workbench](images/08-recipe-save.jpg)

下次要用时，打开命令中心输入名字：

![图 9：命令中心里输入 rnaseq，出现 Recipe: rnaseq-workbench，右侧标着 new window](images/09-recipe-find.jpg)

回车后，WispTerm 开一个新窗口，按保存时的样子摆好面板，每个面板都在原来的目录里：

![图 10：在新窗口里恢复出的工作台：左边一块，右边上下两块，都在 rnaseq-demo 目录](images/10-recipe-restored.jpg)

**看到什么算成功**：新窗口的面板布局和保存时一样，每个提示符都显示 `~/rnaseq-demo`。

Recipe 保存的是**布局和目录**，不保存终端里的输出，也不会自动重新运行命令。恢复出来的每个面板都是新的终端。

想把布局分享给同学，在命令中心运行 **导出 Recipe** 存成一个 JSON 文件；对方用 **导入 Recipe** 导入就能用。

## 回顾

- 一个标签页可以分成多个面板：`Ctrl+Shift++` 向右、`Ctrl+Shift+-` 向下（macOS 把 `Ctrl` 换成 `Cmd`）。
- 布局命令都在命令中心里搜"分屏"；切换方向 `Ctrl+Shift+L`，均分 `Ctrl+Shift+Z`。
- 命令中心里直接输入主题名就能换主题，`Ctrl++` / `Ctrl+-` 调字号。
- **保存工作区 Recipe** 存下布局，下次在命令中心输入名字一键恢复。

## 练习

1. 搭一个"左边看 `README.md`、右边看结果文件列表"的两栏工作台，保存成 Recipe，叫 `two-columns`。
2. 关掉这个窗口，再从命令中心把 `two-columns` 恢复出来。

## 常见问题

**现象**：分屏之后，标签栏上的名字不见了。
**处理**：名字记在面板上。点回你改过名字的那个面板，名字就会出现；也可以给新面板再起一个名字。

**现象**：在全屏程序（vim、htop、Claude Code）里按 `Alt` + 方向键切不了面板。
**处理**：这时方向键交给了程序本身。用 `Ctrl+Shift+[` / `Ctrl+Shift+]`，或者直接用鼠标点。

**现象**：恢复 Recipe 后，之前跑的命令没有了。
**处理**：这是正常的。Recipe 只记布局和目录，命令需要重新运行。

## 下一期

[E06 在本机打开远程 JupyterLab](../06-jupyter-forward/)。

---

**制作信息**：WispTerm 1.48.0 · macOS · 2026-12-15 · 截图由 Claude Computer Use 在隔离的演示环境
（`tutorials/tools/demo-env.sh`，演示 HOME 放在 `/Users/Shared/wispterm-demo`）中实际操作截取，未合成、未修图，原始尺寸 1456×827。
分屏、切换方向和保存 Recipe 都是通过命令中心执行的；快捷键取自命令中心里显示的绑定，没有逐个实际按过。
Windows 上没有实机走过这一期。
