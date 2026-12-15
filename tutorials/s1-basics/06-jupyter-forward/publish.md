# E06 发布信息

- **BV 号**：（发布后填写）
- **发布日期**：
- **合集**：第一季 入门篇：不用 AI，先把终端用顺

## 标题

【WispTerm 生信入门 第 6 期】服务器上的 Jupyter，点一下就在本机打开

备选：

- 【WispTerm 生信入门 第 6 期】端口转发终于讲明白了
- localhost:8888 打不开？｜WispTerm 入门第 6 期

## 封面文案

主标题：端口转发
副标题：给生物学家的终端课 · 第 6 期

封面画面用 `images/02-jupyter-browser.jpg`。

## 简介

Jupyter 跑在服务器上，浏览器打开 localhost 却什么都没有？
这一期讲端口转发：按住 Ctrl 点 Jupyter 的地址直接打开；或者建一条固定规则，用自己的浏览器访问；再顺带讲讲反向转发。
第一季最后一期。

分章（解说版：截图加旁白，时长 2 分 10 秒）：
00:00 点一下就打开
00:08 这一期做什么
00:17 为什么本机打不开
00:28 启动 Jupyter
00:45 最快：点一下地址
00:56 固定：端口转发页
01:05 填写规则
01:21 启动规则
01:36 反过来：反向转发
01:46 回顾
01:59 第二季预告

图文版和练习数据：https://github.com/xuzhougeng/wispterm/tree/main/tutorials
下载 WispTerm：https://github.com/xuzhougeng/wispterm/releases/latest

## 标签

WispTerm、Jupyter、端口转发、SSH、终端、科研工具、生信入门、生信

## 置顶评论

启动 Jupyter：jupyter lab --no-browser --port 8899
最快：按住 Ctrl（Mac 是 Cmd）点输出里 127.0.0.1 开头的地址
固定规则：新建会话 → 端口转发 → N 新建 → 回车保存 → 空格启动
忘了 token：在服务器上运行 jupyter server list

第二季讲 AI，你最想让 AI 帮你做什么？
