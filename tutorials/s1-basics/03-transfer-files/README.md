# E03 服务器上的图怎么预览、下载和回传

> **这一期解决什么**：在服务器上画了一张图，要先下载到本地才能看；传个数据还得另开一个 Xftp。
> **学完能做到**：在服务器上直接预览图片、PDF 和表格，点一下就下载，选个文件夹就上传。
> **需要准备**：E02 里保存好的 SSH 配置；本机的 `rnaseq-demo` 副本和服务器上可写的练习目录。
> **视频**　[第 3 期 · 05:14](https://www.bilibili.com/video/BV1LZUNzUEEX/) · [完整合集](https://space.bilibili.com/249108235/lists/9810425?type=season) · [跟练分镜](script.md)

快捷键先写 Windows，括号里是 macOS。下面的操作都要从 **新建会话 → SSH** 里保存的配置登录；在本机终端里手动敲 `ssh` 登录的会话，用不了远程文件功能。

## 1. 先让服务器告诉 WispTerm "我在哪个目录"

WispTerm 要知道你在服务器上 `cd` 到了哪里，才能找到相对路径的文件、把文件传到对的地方。这需要服务器的 Shell 每次换目录时报告一下当前目录（终端里叫 OSC 7，[Ghostty 的 zsh 集成](https://github.com/ghostty-org/ghostty/blob/main/src/shell-integration/zsh/ghostty-integration)也会在切换目录时报告路径）。如果文件面板已经跟随 `cd` 变化，直接看第 2 步。

先看服务器用的是哪种 Shell：

```bash
echo $SHELL
```

把对应的一段加到服务器上的启动文件里，然后重新登录一次。

**zsh**（`/usr/bin/zsh`），加到 `~/.zshrc`：

```zsh
__wispterm_report_cwd() {
  printf '\033]7;file://%s%s\a' "${HOST:-localhost}" "$PWD"
}
autoload -Uz add-zsh-hook
add-zsh-hook chpwd __wispterm_report_cwd
add-zsh-hook precmd __wispterm_report_cwd
```

**bash**（`/bin/bash`），加到 `~/.bashrc`：

```bash
__wispterm_report_cwd() {
  printf '\033]7;file://%s%s\a' "${HOSTNAME:-localhost}" "$PWD"
}
PROMPT_COMMAND="__wispterm_report_cwd${PROMPT_COMMAND:+;$PROMPT_COMMAND}"
```

只想先试一下、不改启动文件的话，把上面那段直接粘贴进当前终端回车，只对这次登录有效。演示里就是这么做的。

没有这一步也能用文件浏览器，只是它会停在你的家目录；WispTerm 会在状态栏提示 `SSH cwd unknown`，点它能看到同样的设置说明。

## 2. 打开远程文件浏览器

先按 `Ctrl+Shift+Alt+E`（macOS 用 `Cmd+Shift+Opt+E`）打开**文件浏览器**。服务器上还没有项目时，在远程终端执行下面三行。

```bash
mkdir -p ~/wispterm-demo
cd ~/wispterm-demo
ls
```

确认右侧显示 **REMOTE Explorer**，当前目录中没有同名项目。点一下面板，按 `Shift+U` 选择本机的 `rnaseq-demo` 文件夹。等待上传完成。如果之前已传过，直接从这里继续。

进入服务器上的项目，检查文件层级。

```bash
cd ~/wispterm-demo/rnaseq-demo
ls results/*
```

![跟练版 · 核对远程文件面板标题](images/01-lesson.jpg)

**看到什么算成功**：右侧面板标题是 **REMOTE Explorer**，里面是服务器上的 `data`、`results`、`scripts`、`README.md`。

单击文件夹展开或收起。

## 3. 直接在服务器上看图

和第 1 期在本机一样：按住 `Ctrl`（macOS：`Cmd`）点击终端输出里的 `results/volcano.png`。

![跟练版 · 火山图预览](images/02-lesson.jpg)

图是从服务器上读过来的，不用手动另存到下载目录。预览仍会传输文件内容，也可能使用本机缓存。预览面板底部显示的是服务器上的路径。

**看到什么算成功**：火山图出现在终端右边，底部路径是服务器上的路径。

PDF 和表格也一样。在文件浏览器里双击 `figures.pdf`：

![跟练版 · 打开报告](images/03-lesson.jpg)

点一下 PDF 预览面板，按 `PageDown` 翻到下一页，`PageUp` 翻回来：

![跟练版 · 报告第二页的热图](images/04-lesson.jpg)

**看到什么算成功**：PDF 面板底部的页码从 1 变成 2，图变成样本相关性热图。对照组三个重复之间、热处理组三个重复之间相关性都接近 1，两组之间低一些，说明分组是清楚的。

## 4. 点一下就下载

想把图放进组会 PPT，就要下载到本机。按住 `Ctrl+Shift`（macOS：`Cmd+Shift`）把鼠标移到终端里的路径上，路径会出现下划线，点一下：

![跟练版 · 下载完成的提示](images/05-lesson.jpg)

**看到什么算成功**：右下角出现绿色的"已下载"提示，文件在本机的"下载"文件夹（Windows：`%USERPROFILE%\Downloads`；macOS：`~/Downloads`）。

下载在后台进行，大文件也不会卡住终端。

## 5. 上传数据

两种方式，传到的都是**终端当前所在的目录**：

- **拖进来**：把本机的文件或文件夹直接拖到服务器的终端窗口上。
- **选文件夹**：点一下文件浏览器，按 `Shift+U`，在弹出的对话框里选一个本机文件夹。

跟练时，在本机新建 `new-samples` 文件夹，把 `data/samples.tsv` **复制**一份进去。确认远程面板停在项目根目录，且没有同名文件夹。按 `Shift+U` 选中本机新建的文件夹，传完后运行下面的命令。

```bash
ls new-samples
```

![跟练版 · 远程文件夹中的上传示例](images/06-lesson.jpg)

**看到什么算成功**：文件浏览器里多出 `new-samples`，`ls new-samples` 输出 `samples.tsv`。截图中用过的 `heat_rep4.fastq` 是另一个上传示例，练习包里没有这个文件。

上传之前确认终端在你想放文件的目录里。第 1 步没做的话，WispTerm 不知道你在哪个目录，会提示 `SSH cwd unknown`，不会去猜。

## 回顾

- 先检查文件面板能否跟着 `cd` 变化。需要时只在当前会话试用对应的目录报告设置。
- `Ctrl+Shift+Alt+E` 打开远程文件浏览器，双击预览。
- 按住 `Ctrl` 点路径预览，按住 `Ctrl+Shift` 点路径下载（macOS 把 `Ctrl` 换成 `Cmd`）。
- 拖进终端，或者在文件浏览器里按 `Shift+U`，就能上传。

## 练习

1. 在服务器上用 `Rscript scripts/plot_volcano.R` 重新画一次图，然后直接预览 `results/volcano.png`。
2. 把 `results/deg.csv` 下载到本机，用 Excel 打开。

## 常见问题

**现象**：文件浏览器停在家目录，不跟着 `cd` 走。
**处理**：第 1 步那段没生效。确认加到了对的文件（zsh 是 `~/.zshrc`，bash 是 `~/.bashrc`），然后重新登录一次。

**现象**：下载失败。
**处理**：看提示里的错误信息。常见原因是本机的"下载"文件夹不存在，或者服务器上那个文件没有读权限。

**现象**：拖文件进来没反应。
**处理**：确认是拖到用 SSH 配置登录的那个终端上，并且 WispTerm 已经知道当前目录（第 1 步）。

## 下一期

E04：任务不掉线。合上电脑，比对还在服务器上跑。

---

本页标为「跟练版」的画面取自成片。它们用原始操作局部和讲解卡展示步骤，避开账号、路径和凭据。以下记录说明原始截图的来源。

**制作信息**：WispTerm 1.48.0 · macOS · 2026-12-15 · 截图由 Claude Computer Use 在隔离的演示环境
（`tutorials/tools/demo-env.sh`）中实际操作截取，未合成、未修图，原始尺寸 1456×827。
服务器是作者课题组的真实服务器（Ubuntu 24.04，zsh），部分原始截图包含账号和路径，跟练版只展示文件面板或预览区域。
演示时第 1 步那段是直接粘贴进当前会话的，没有改服务器上的 `~/.zshrc`。上传演示用的是 `Shift+U`，拖拽上传没有实际录制。
第一次下载失败过一次，原因是演示用的独立 HOME 里没有 `Downloads` 文件夹；建好以后下载成功。Windows 上没有实机走过这一期。
