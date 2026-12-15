# E04 发布信息

- **BV 号**：（发布后填写）
- **发布日期**：
- **合集**：第一季 入门篇：不用 AI，先把终端用顺

## 标题

【WispTerm 生信入门 第 4 期】合上电脑，比对还在服务器上跑

备选：

- 【WispTerm 生信入门 第 4 期】不用记 tmux 命令，任务断网也不丢
- 网一断任务就没了？｜WispTerm 入门第 4 期

## 封面文案

主标题：断网不断任务
副标题：给生物学家的终端课 · 第 4 期

封面画面用 `images/03-reattached.jpg`。

## 简介

比对跑了一半，笔记本一合盖、网络一断，任务就没了？
这一期用 WispTerm 的 tmux 入口在服务器上开一个不会断的终端，断开以后一个回车接回来。
需要服务器上装有 tmux（用 tmux -V 查看）。

分章（解说版：截图加旁白，时长 1 分 36 秒）：
00:00 断网不断任务
00:07 这一期做什么
00:15 为什么会断
00:27 打开 tmux 标签页
00:40 跑一个长任务
00:47 断开，再接回来
01:02 别用关闭来离开
01:15 回顾
01:27 下期预告

图文版和练习数据：https://github.com/xuzhougeng/wispterm/tree/main/tutorials
下载 WispTerm：https://github.com/xuzhougeng/wispterm/releases/latest

## 标签

WispTerm、Linux、tmux、SSH、终端、科研工具、生信入门、生信

## 置顶评论

本期步骤：新建会话（Ctrl+Shift+T）→ tmux → 选服务器
离开但让任务继续跑：直接退出 WispTerm 或切走，不要关闭 tmux 标签页
其他客户端接回：tmux ls；tmux attach -t wispterm-服务器名

你在服务器上跑过最久的任务是多久？
