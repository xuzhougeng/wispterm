# E07 配好终端 AI，发出第一个问题

> **这一期解决什么**：想在终端里用 AI，但 API、Base URL、模型 ID 都是什么，一头雾水。
> **学完能做到**：给 WispTerm 配好一个模型服务，打开副驾问出第一个问题，知道怎么换模型。
> **需要准备**：一个模型服务的 API Key（DeepSeek、MiniMax 等），账号里有余额。
> **视频**　[第 7 期 · 05:49](https://www.bilibili.com/video/BV1ioUNzJEhe/) · [完整合集](https://space.bilibili.com/249108235/lists/9810425?type=season) · [跟练分镜](script.md)

快捷键先写 Windows，括号里是 macOS。

## 1. 先搞懂三个词

| 词 | 是什么 | 例子 |
| --- | --- | --- |
| **API Key** | 服务商发给你的一串密钥，相当于账号密码。按调用量扣费 | `sk-` 开头的一长串 |
| **接口地址（Base URL）** | 程序调用模型的网址，不是网页版聊天的地址 | `https://api.deepseek.com` |
| **模型 ID** | 服务商规定的模型名字，要一字不差 | `deepseek-flash` |

API Key 只填在 WispTerm 的配置表单里，不要发到聊天、群里或截图里。

## 2. 最快的方法：快速配置 DeepSeek

到 DeepSeek 开放平台创建 API Key，确认账号有余额。打开命令中心（`Ctrl+Shift+P`，macOS：`Cmd+Shift+P`），搜"快速配置"，运行 **设置：快速配置 AI**：

![图 1：快速配置 AI：去 platform.deepseek.com 创建 key，粘贴到 API Key 一行，再选校验并保存](images/01-quick-config.jpg)

把 Key 粘贴到 **API Key** 一行，移到 **校验并保存**，回车。校验通过后，WispTerm 会建好一个 `deepseek-flash` 的配置，直接就能用。

**看到什么算成功**：没有报错，表单关闭。

## 3. 用别家的服务：新建 LLM 提供方

用的不是 DeepSeek，就手动建一个。命令中心搜"管理 AI"，运行 **管理 AI 配置**：

![图 2：命令中心里搜"管理 AI"，选中管理 AI 配置](images/02-manage-ai.jpg)

![图 3：LLM 提供方列表：新建、编辑、删除](images/03-provider-list.jpg)

选 **新建 LLM 提供方**，回车。表单里预填的是 DeepSeek 的默认值：

![图 4：新建表单的默认值：DeepSeek、api.deepseek.com、deepseek-flash](images/04-new-form-default.jpg)

用 `Tab` 或 `↑` `↓` 移动，删掉旧内容再输入；带 `<-/->` 的行用 `←` `→` 切换。下面以 MiniMax 为例：

| 字段 | 怎么填 | MiniMax 示例 |
| --- | --- | --- |
| 配置名称 | 自己认得的名字 | `MiniMax` |
| 接口地址 | 服务商文档里的 API 地址 | `https://api.minimaxi.com/v1` |
| API 密钥 | 你的 Key | （粘贴） |
| 模型 | 服务商给的模型 ID | `MiniMax-M4` |
| 协议 | 按服务商文档选；大多数是 `chat_completions` | `chat_completions` |
| 智能体 | `true` 才能让 AI 执行命令、读写文件 | `true` |
| 视觉 | 模型能看图才打开 | `off` |

![图 5：填好的 MiniMax 表单，光标停在 API 密钥一行](images/05-new-form-filled.jpg)

粘贴密钥后，选 **保存并打开**，会直接打开一个对话；只想先存着就选 **保存**。

## 4. 打开副驾，问第一个问题

按 `Ctrl+Shift+T`（macOS：`Cmd+Shift+T`）打开 **新建会话**，选 **副驾**：

![图 6：新的副驾标签页，顶部显示模型名，右上角是推理强度、Agent 标记、权限和状态](images/06-copilot-empty.jpg)

先看顶部的配置名。截图里的测试对话用了另一份已配好的服务，按你自己账号的可用模型和协议填写。跟练只需要发一句话。

```text
只用三句话解释终端的当前目录。不读取文件，不执行命令。
```

正常收到文字回复就能验证基本连通性。意外出现的工具调用可以拒绝。截图中的原始问题如下。

```text
你好，我是做植物热胁迫转录组的研究生。用三句话告诉我你能在终端里帮我做什么。
```

![图 7：AI 的第一条回复，底部一行是用时、速度和 token 用量](images/07-first-reply.jpg)

**看到什么算成功**：收到回复，状态变成 `Done`，底部出现用时和 token 统计。

- 顶部右边：**Agent** 表示 AI 可以调用工具、执行命令；**Ask** 是当前的权限，表示每次执行前先问你（E09 详细讲）。
- 回答进行中按 `Esc` 停止。

## 5. 换模型

在输入框输入 `/model` 回车，选另一份配置。只换当前这个对话，不改全局默认：

![图 8：切换模型列表](images/08-switch-model.jpg)

## 回顾

- API Key、接口地址、模型 ID 三样东西配齐，就能用。
- DeepSeek：命令中心运行 **设置：快速配置 AI**，粘贴 Key 即可。
- 其他服务：**管理 AI 配置 → 新建 LLM 提供方**，按服务商文档填。
- **新建会话 → 副驾** 开始对话，`/model` 换模型。

## 练习

1. 配好一个模型服务，问它："fastq 文件每四行分别是什么？"
2. 用 `/model` 看看你有几份配置。

## 常见问题

**现象**：报 401 或 403。
**处理**：Key 填错或没有权限，重新复制一遍，注意不要带空格。

**现象**：报 404。
**处理**：接口地址、协议或模型 ID 写错了，对照服务商文档逐个核对。

**现象**：报 429。
**处理**：额度用完或调用太频繁，去服务商后台看余额。

**现象**：一直转圈，最后超时。
**处理**：网络连不上服务商。需要代理的话，在 **设置 → AI 与集成** 里打开"使用代理"。

## 下一期

E08：报错看不懂？选中，发给 Copilot。

---

**制作信息**：WispTerm 1.48.0 · macOS · 2026-12-15 · 截图由 Claude Computer Use 在隔离的演示环境
（`tutorials/tools/demo-env.sh`，演示 HOME 在 `/Users/Shared/wispterm-demo`）中实际操作截取，未合成、未修图，原始尺寸 1456×827。
演示里的对话用的模型是 `deepseek-flash`，通过作者本机的 Magpie 网关接入（所以配置名显示为 Magpie）；你按 E07 配好 DeepSeek 或其他服务后，操作完全一样，回答内容会有差别。
MiniMax 表单只演示了填法，没有保存（API 密钥留空）；快速配置 AI 的表单打开后直接关闭了，没有填 Key。Windows 上没有实机走过这一期。
