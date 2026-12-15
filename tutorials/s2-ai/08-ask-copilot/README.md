# E08 看不懂 R 报错？选中两行问副驾

> **这一期解决什么**：conda 装不上、R 包报错，复制到网页里再问一遍，来回切换还容易漏信息。
> **学完能做到**：在终端里选中报错，一步发给 AI，让它结合报错解释原因、给出解决办法。
> **需要准备**：E07 里配好的 AI。
> **视频**　[第 8 期 · 05:21](https://www.bilibili.com/video/BV1VcUKz2EoF/) · [完整合集](https://space.bilibili.com/249108235/lists/9810425?type=season) · [跟练分镜](script.md)

快捷键先写 Windows，括号里是 macOS。

## 1. 先遇到一个报错

演示里在本机加载一个没装的 R 包：

```bash
Rscript -e 'library(DESeq2)'
```

当前 R 找不到这个包时才会出现下面的错误。没装 R 或者 R 已经能加载这个包，都可以运行下面两行来**模拟输出**。它们只显示文字。

```bash
echo "Error in library(DESeq2)"
echo "there is no package called 'DESeq2'"
```

## 2. 选中报错

用鼠标拖选报错的几行：

![图 1：选中两行报错，高亮显示](images/01-select-error.jpg)

## 3. 发送给 Copilot

打开命令中心（`Ctrl+Shift+P`，macOS：`Cmd+Shift+P`），搜"发送给"，运行 **发送给 Copilot**。

选中的内容会作为一张折叠的 **上文摘要** 卡片放进副驾的输入区：

![图 2：副驾里出现一张"上文摘要 ### Terminal Selection"卡片](images/02-context-card.jpg)

没有选中任何内容时，发送的是终端最近的输出。这个命令也可以在配置文件里绑定快捷键（动作名 `send_to_copilot`）。

## 4. 把问题说清楚

跟练先问一个能自己验证的问题。

```text
这是本机终端里运行 Rscript 的示例输出。请引用关键报错，分开写已知事实和待确认项，只给一条只读检查建议，先不要执行。
```

装了 R 的同学可以查一下本次使用的库目录。没有 R 就直接看回答能否分清事实和猜测。

```bash
Rscript -e 'print(.libPaths())'
```

原图展示了进一步询问安装方法的例子。

```text
这个报错是什么意思？在 R 里应该怎么装？只告诉我怎么做，先不要执行。
```

![图 3：AI 先解释报错含义：DESeq2 是 Bioconductor 包，install.packages 装不上，再分步骤给出安装方法](images/03-answer.jpg)

![图 4：回答后面还给了国内镜像设置和编译报错的处理办法](images/04-answer-more.jpg)

**验收**　回答应指出当前 R 找不到包，仍要核对库路径和使用的环境。单凭这句报错判断不了整台机器是否装过它。需要安装时再查 [Bioconductor 的 DESeq2 页面](https://bioconductor.org/packages/release/bioc/html/DESeq2.html)。本次练习到此为止。

提问的小技巧：

- **说清楚范围**："只告诉我怎么做，先不要执行"，或者"可以帮我直接装"。
- **说清楚环境**：本机还是服务器，conda 环境叫什么，R 是哪个版本。
- **一次一个问题**，解决了再问下一个。

## 5. 在终端旁边开一个副驾

在终端标签页按 `Ctrl+Shift+A`（macOS：`Cmd+Shift+A`），会在右侧打开一个和当前终端关联的副驾侧栏，一边看输出一边问。再按一次收起。

## 回顾

- 选中报错 → 命令中心 **发送给 Copilot** → 写清楚问题。
- 没选中时，发送的是最近的终端输出。
- `Ctrl+Shift+A` 在终端旁边打开副驾侧栏。
- 说清楚"要不要执行"和你的环境，回答会准很多。

## 练习

1. 在终端里运行 `python3 -c "import scanpy"`，把报错发给 Copilot，问怎么装。
2. 把 `head -4 data/fastq/ctrl_rep1.fastq` 的输出发给 Copilot，让它解释第四行。

## 常见问题

**现象**：发送后副驾里看不到我选的内容。
**处理**：内容在那张折叠的"上文摘要"卡片里，点一下可以展开。

**现象**：AI 直接开始执行命令了。
**处理**：在问题里写明"先不要执行"。默认权限是 **Ask**，执行前会先弹出确认，按 `Esc` 拒绝即可（见 E09）。

## 下一期

E09：让 Agent 替你动手：从 fastq 到质控报告。

---

**制作信息**：WispTerm 1.48.0 · macOS · 2026-12-15 · 截图由 Claude Computer Use 在隔离的演示环境
（`tutorials/tools/demo-env.sh`，演示 HOME 在 `/Users/Shared/wispterm-demo`）中实际操作截取，未合成、未修图，原始尺寸 1456×827。
演示里的对话用的模型是 `deepseek-flash`，通过作者本机的 Magpie 网关接入（所以配置名显示为 Magpie）；你按 E07 配好 DeepSeek 或其他服务后，操作完全一样，回答内容会有差别。
本机没有装 DESeq2，所以第 1 步的报错是真实的。演示时"发送给 Copilot"打开的是一个新的副驾，对话中心把它的来源记为"侧栏"。Windows 上没有实机走过这一期。
