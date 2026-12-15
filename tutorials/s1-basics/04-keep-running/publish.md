# E04 发布信息 · 跟练版

- **B 站**　[BV1joUNzJEG3](https://www.bilibili.com/video/BV1joUNzJEG3/) · 原 BV 换稿 · 2026-12-15（北京时间）
- **合集**　[WispTerm 生信入门](https://space.bilibili.com/249108235/lists/9810425?type=season) · 04 用 tmux 验证断线后任务还在跑
- **时长**　播放器 05:17 · 本地成片 05:17（四舍五入）
- **投稿设置**　科技数码 · 含 AI 生成内容（MiniMax 合成旁白）
- **封面**　断线之后 / 任务还在跑吗（本地 e04-cover.jpg）

## 标题

【WispTerm 生信入门 第 4 期】用 tmux 验证断线后任务还在跑

## 简介

```text
用一个带时间戳的小循环验证断开前后的进度，认清退出客户端和关闭远程面板的区别。
已保存的 SSH 配置和一台允许使用 tmux 的 Linux 服务器。只在空闲的练习会话中测试。
演示基于 WispTerm 1.48.0，使用模拟项目和 AI 合成旁白。

00:00 用两行时间戳证明任务在跑
00:24 先检查服务器上的 tmux
01:16 从正确的入口开始
02:15 运行一个三分钟的计数器
02:49 离开客户端和关闭面板的区别
04:07 接回空窗口时怎么查

练习数据 https://github.com/xuzhougeng/wispterm/tree/main/tutorials/demo-data/rnaseq-demo
下载 WispTerm https://github.com/xuzhougeng/wispterm/releases/latest

空闲练习面板中运行
for i in $(seq 1 60); do echo "$(date +%T) batch $i"; sleep 3; done
```

## 标签

WispTerm、Linux、终端、生信入门、科研工具、tmux、SSH、长任务

## 已置顶评论

```text
跟练命令（02:13）
新建会话 → tmux → 选择服务器。只在空闲的练习面板里运行这一行
for i in $(seq 1 60); do echo "$(date +%T) batch $i"; sleep 3; done
记下离开前的批次号，保存好其他工作后退出客户端，约 20 秒后从同一入口接回。看一看离开期间有没有新的时间戳。别点关闭面板。
```
