# E04 任务不掉线：合上电脑，比对还在跑

> **这一期解决什么**：在服务器上跑了一半的比对，笔记本一合盖、网络一断，任务就没了。
> **学完能做到**：用 WispTerm 的 tmux 入口在服务器上开一个"不会断"的终端，断开之后一个回车接回来，任务一直在跑。
> **需要准备**：E02 里保存好的 SSH 配置；服务器上装了 tmux（大多数 Linux 服务器自带，用 `tmux -V` 查看）。
> **视频**：待发布

快捷键先写 Windows，括号里是 macOS。

## 1. 为什么任务会断

普通的 SSH 终端里，你跑的程序挂在这次登录上。网络一断、电脑一睡、窗口一关，这次登录结束，程序也跟着被结束。

**tmux** 是服务器上的一个程序，它替你在服务器上"挂着"一个终端。你断开了，tmux 里的终端还在，里面的任务接着跑；你再连上来，就能接回原来的画面。

WispTerm 把 tmux 做成了一个入口，你不需要记任何 tmux 命令。

## 2. 打开一个 tmux 标签页

按 `Ctrl+Shift+T`（macOS：`Cmd+Shift+T`）打开**新建会话**，选 **tmux**，再选要连的服务器：

![图 1：tmux SSH Profile 列表里选中 lab-server](images/01-tmux-profile.jpg)

回车后会开一个新标签页。它看起来和普通的 SSH 终端一样，区别在于这个终端住在服务器的 tmux 里。

每台服务器对应一个固定的 tmux 会话，名字是 `wispterm-` 加上服务器名称，比如 `wispterm-lab-server`。第一次进入时新建，以后进入就是接回这一个。

## 3. 在里面跑长任务

进入项目，开始跑任务。演示里用一个每 3 秒打印一行的循环代替真实的比对：

```bash
cd ~/wispterm-demo/rnaseq-demo
for i in $(seq 1 300); do echo "[$(date +%T)] aligning batch $i/300 ..."; sleep 3; done
```

![图 2：tmux 标签页里循环开始运行，打印出前 4 批](images/02-job-running.jpg)

真实分析里，这里换成你的比对或定量命令，比如 `bash run_alignment.sh`。

## 4. 断开，再接回来

现在模拟"合上电脑"：直接退出 WispTerm（或者断网、让电脑睡眠）。

过一会儿重新打开 WispTerm，再走一遍 **新建会话 → tmux → lab-server**：

![图 3：重新接回后，循环已经跑到第 28 批，时间戳一直在往前走](images/03-reattached.jpg)

**看到什么算成功**：画面接着往下打印，批次号比断开前大，中间的时间戳是连续的。WispTerm 关着的那段时间，任务一直在服务器上跑。

## 5. 一个要注意的地方：别用"关闭"来离开

在 tmux 标签页里按 `Ctrl+Shift+W`（macOS：`Cmd+W`）关闭面板时，WispTerm 会先问你：

> Close this terminal? This terminal pane will be closed.

这里点 **Close**，结束的是服务器上 tmux 里的那个面板，里面的任务也会被结束。

所以：

- **想离开但让任务继续跑**：直接退出 WispTerm、合上电脑，或者切到别的标签页。不要关闭这个 tmux 标签页。
- **任务跑完了，不要这个终端了**：再用关闭。

## 6. 不用 WispTerm 也能接回来

tmux 是服务器上的标准工具。在任何 SSH 客户端里，都可以用下面的命令看有哪些会话、接回哪一个：

```bash
tmux ls
tmux attach -t wispterm-lab-server
```

在 tmux 里按 `Ctrl+B` 再按 `D`，是"离开但不结束"（detach）。

## 回顾

- 普通 SSH 终端断开，任务就没了；tmux 里的任务不会。
- **新建会话 → tmux → 选服务器**，就开了一个住在 tmux 里的终端。
- 断开后再走一遍同样的入口，接回原来的画面。
- 想让任务继续跑，不要关闭 tmux 标签页，直接退出或切走。

## 练习

1. 在 tmux 标签页里运行 `top`，退出 WispTerm，过一分钟再接回来，看 `top` 是否还在。
2. 在任意终端里运行 `tmux ls`，找到 `wispterm-` 开头的会话。

## 常见问题

**现象**：选 tmux 后报错，或者马上断开。
**处理**：服务器上可能没装 tmux。登录服务器运行 `tmux -V`，没有的话请管理员安装（Ubuntu 上是 `sudo apt install tmux`）。

**现象**：tmux 里鼠标拖选文字选不中。
**处理**：tmux 开了鼠标模式时，拖动交给了 tmux。按住 `Shift` 再拖，就是 WispTerm 自己的选择。

**现象**：服务器重启之后，接回来是空的。
**处理**：tmux 只能撑住网络断开，撑不住服务器重启。重要的长任务，最好让脚本把结果和日志写进文件。

## 下一期

E05：布置你的分析工作台。一个标签页里看脚本、跑命令、盯进度。

---

**制作信息**：WispTerm 1.48.0 · macOS · 2026-12-15 · 截图由 Claude Computer Use 在隔离的演示环境
（`tutorials/tools/demo-env.sh`）中实际操作截取，未合成、未修图，原始尺寸 1456×827。
服务器是作者课题组的真实服务器（Ubuntu 24.04，tmux 3.4）。"断开"是通过退出演示用的 WispTerm 实现的，退出约 20 秒后重新打开并接回。
tmux 会话名 `wispterm-lab-server` 和关闭面板时结束 tmux 面板的行为，来自演示时 WispTerm 的日志和源码（`kill-pane`）。
Windows 上没有实机走过这一期。
