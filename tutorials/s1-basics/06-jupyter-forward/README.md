# E06 本机打开远程 JupyterLab

> **这一期解决什么**：Jupyter 跑在服务器上，浏览器打开 `127.0.0.1:8888` 却什么都没有；"端口转发"听了好几遍还是不懂。
> **学完能做到**：点一下 Jupyter 打印的地址就在 WispTerm 里打开；或者建一条固定的转发规则，用自己的浏览器访问。
> **需要准备**：E02 里保存好的 SSH 配置；服务器上装好 JupyterLab（或 RStudio Server）。
> **视频**　[第 6 期 · 05:54](https://www.bilibili.com/video/BV1joUNzJEUg/) · [完整合集](https://space.bilibili.com/249108235/lists/9810425?type=season) · [跟练分镜](script.md)

快捷键先写 Windows，括号里是 macOS。

## 1. 为什么本机打不开

服务器上的 Jupyter 默认只听服务器自己的 `127.0.0.1`，也就是"只接待本机来的访问"。你的笔记本对服务器来说是外人，所以直接访问不了。

**端口转发**就是借 SSH 这条已经连通的线，在你的电脑上开一个端口，把访问原样送到服务器的那个端口。对 Jupyter 来说，访问像是从服务器自己发来的。

## 2. 在服务器上启动 Jupyter

用 SSH 配置登录服务器，进入项目，启动 JupyterLab：

```bash
cd ~/wispterm-demo/rnaseq-demo
jupyter lab --no-browser --port 8899
```

- `--no-browser`：服务器上没有浏览器，不用它自己去打开。
- `--port 8899`：用哪个端口。课题组服务器上很多人共用，常用的 8888 往往已经被别人占了，换一个没人用的。

确认启动输出中的实际端口。若 8899 被占用，后面的 Remote port 也要跟着改。

地址示例为 `http://127.0.0.1:8899/lab?token=…`。省略号代表实际凭据，不要照抄这个链接。

完整链接含有登录凭据。只在自己屏幕上查看，分享时隐藏启动日志、地址栏和 `jupyter server list` 输出。登录方式以自己的服务配置为准。参阅 [Jupyter Server 身份验证说明](https://jupyter-server.readthedocs.io/en/latest/operators/security.html)。

## 3. 最快的方法：点一下地址

按住 `Ctrl`（macOS：`Cmd`）点击输出里 `http://127.0.0.1:8899/lab?token=…` 这一行。

![跟练版 · 在 JupyterLab 文件树里确认项目](images/02-lesson.jpg)

**看到什么算成功**：右侧出现 JupyterLab，文件列表是服务器上项目里的文件。

这一步 WispTerm 自动做了两件事：在本机开了一个通到服务器 8899 端口的隧道，再用内置浏览器打开它。token 在地址里，所以不用再输密码。

想用自己平时的浏览器打开，在配置文件里加一行：

```text
url-open-mode = system-browser
```

点地址时就会交给系统默认浏览器，隧道照样自动建好。

## 4. 固定的方法：端口转发管理页

每天都要用的服务，建一条固定规则更省事。按 `Ctrl+Shift+T`（macOS：`Cmd+Shift+T`）打开**新建会话**，选 **端口转发**：

![图 3：端口转发页面，还没有规则，底部列出 n 新建、e 编辑、space 启停等按键](images/03-forward-empty.jpg)

按 `N` 新建一条规则，用 `↑` `↓` 移动，`←` `→` 或空格切换选项：

| 字段 | 填什么 | 演示里 |
| --- | --- | --- |
| Name | 给自己看的名字 | `Jupyter` |
| Profile | 走哪台服务器的 SSH | `lab-server` |
| Direction | `Local`：本机访问服务器；`Reverse`：服务器访问本机 | `Local` |
| Local host / Local port | 本机这一头 | `127.0.0.1` / `8900` |
| Remote host / Remote port | 服务器那一头，也就是 Jupyter 的端口 | `127.0.0.1` / `8899` |
| Auto start | 打开 WispTerm 时是否自动启动这条规则 | 跟练先关闭，原图已开启 |

![图 4：新建转发规则表单：Jupyter，lab-server，Local，本机 8900 到服务器 8899](images/04-forward-form.jpg)

演示里本机端口填的是 8900，因为上一步点地址时，8899 已经被自动建的隧道用了。没做上一步的话，两边都填 8899 最好记。

按回车保存。回到列表，选中这条规则按**空格**启动：

![图 5：规则状态变成 Running：local 127.0.0.1:8900 -> remote 127.0.0.1:8899](images/05-forward-running.jpg)

**看到什么算成功**：右边的状态从 `Stopped` 变成 `Running`。

现在用任何浏览器打开 `http://127.0.0.1:8900`，就是服务器上的 JupyterLab。第一次会让你输入 token，从第 2 步的输出里复制；忘了的话在服务器上运行 `jupyter server list` 再看一次。

列表里的其他按键：`E` 编辑，`R` 重启，`A` 切换自动启动，`D` 删除。关掉这个标签页不会停止转发；不用了回到列表按空格停掉。

在浏览器里打开 `results/deg.csv`。跟练包的 `regulation` 列有 23 行 `up`、17 行 `down`、160 行 `ns`。如果结果对不上，先核对服务启动目录。用完停掉测试规则，只关闭自己的练习服务。

## 图文补充 5. RStudio Server

服务器装了 RStudio Server 的话，它默认在 8787 端口。新建一条规则，两边都填 `8787`，启动后打开 `http://127.0.0.1:8787`，用你在服务器上的用户名和密码登录。

## 图文补充 6. 反向转发

有的服务器连不上外网，`pip install`、`install.packages()` 都失败，而你的电脑能上网（比如开着代理）。这时用 **Reverse**（反向转发），把你电脑的代理端口借给服务器：

| 字段 | 值 |
| --- | --- |
| Direction | `Reverse` |
| Local host / Local port | `127.0.0.1` / `7890`（你本机代理实际监听的端口） |
| Remote host / Remote port | `127.0.0.1` / `7890` |

启动规则后，在服务器上：

```bash
export HTTP_PROXY=http://127.0.0.1:7890
export HTTPS_PROXY=http://127.0.0.1:7890
```

这两行只对当前这个终端有效。用完运行 `unset HTTP_PROXY HTTPS_PROXY`。

## 回顾

- 服务器上的网页服务只听服务器自己，本机要借 SSH 隧道才能访问。
- 最快：按住 `Ctrl`（`Cmd`）点击 Jupyter 打印的 `127.0.0.1` 地址，自动建隧道并打开。
- 固定：**新建会话 → 端口转发**，`N` 新建，回车保存，空格启停。
- 反向转发让服务器借用你电脑的网络。

## 练习

1. 在服务器上用另一个端口（比如 8901）启动 Jupyter，建一条两边都是 8901 的规则，用自己的浏览器打开。
2. 在 JupyterLab 里打开 `results/deg.csv`，数一数有多少个 `up`。

## 常见问题

**现象**：规则状态是 `Error`。
**处理**：看规则旁边的 SSH 错误。常见原因是本机端口被占用（改一个 Local port）、SSH 配置连不上，或者服务器上的服务没在跑。

**现象**：网页打开是空白或者"拒绝连接"。
**处理**：确认服务器上的 Jupyter 还在运行（关掉启动它的终端，它就停了；长期用的话放进 E04 的 tmux 里跑），端口和规则里的 Remote port 一致。

**现象**：Jupyter 一直让我输入 token。
**处理**：转发只负责把网络接通，不会替你登录。复制启动输出里的 token，或者在服务器上运行 `jupyter server list`。

## 下一期

第一季到这里结束。接着看 [E07 配好终端 AI，发出第一个问题](../../s2-ai/07-setup-ai/)。

---

本页标为「跟练版」的画面取自成片。它们用原始操作局部和讲解卡展示步骤，避开账号、路径和凭据。以下记录说明原始截图的来源。

**制作信息**：WispTerm 1.48.0 · macOS · 2026-12-15 · 截图由 Claude Computer Use 在隔离的演示环境
（`tutorials/tools/demo-env.sh`）中实际操作截取，未合成、未修图，原始尺寸 1456×827。
服务器是作者课题组的真实服务器；JupyterLab 4.7.0 装在服务器演示目录下的独立虚拟环境里，录完后已停止。
固定规则启动后，用 `curl http://127.0.0.1:8900/api` 在本机确认过能拿到服务器上 Jupyter 的响应。
RStudio Server 和反向转发两节没有实际录制。Windows 上没有实机走过这一期。
