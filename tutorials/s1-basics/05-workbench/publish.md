# E05 发布信息

- **BV 号**：（发布后填写）
- **发布日期**：
- **合集**：第一季 入门篇：不用 AI，先把终端用顺

## 标题

【WispTerm 生信入门 第 5 期】一个标签页看脚本、跑命令、盯进度：分屏工作台

备选：

- 【WispTerm 生信入门 第 5 期】分屏 + 主题 + 一键恢复布局，搭好你的分析工作台
- 别再在五个终端窗口之间切来切去了｜WispTerm 入门第 5 期

## 封面文案

主标题：一屏三用
副标题：给生物学家的终端课 · 第 5 期

封面画面用 `images/03-three-panes.jpg`（脚本、运行结果、进度三块同屏）。

## 简介

看脚本一个窗口，跑命令一个窗口，盯进度又一个窗口，切来切去找不到。
这一期在一个标签页里分出三块面板，学会调整布局、换主题和字号，再把布局存成 Recipe，下次一键恢复。
不需要服务器，不需要 AI，接着第 1 期的练习项目做。

分章（解说版：截图加旁白，时长 3 分 20 秒）：
00:00 一屏三用
00:11 这一期做什么
00:22 标签页和面板
00:34 给面板起名字
00:50 向右分屏
01:05 向下分屏，盯进度
01:31 调整布局
01:44 切换分屏方向
01:57 换主题、调字号
02:18 保存工作区 Recipe
02:32 一键恢复
02:52 回顾
03:11 下期预告

图文版和练习数据：https://github.com/xuzhougeng/wispterm/tree/main/tutorials
下载 WispTerm：https://github.com/xuzhougeng/wispterm/releases/latest

## 标签

WispTerm、Linux、终端、分屏、科研工具、生信入门、生信、教程

## 置顶评论

本期快捷键（Mac 把 Ctrl 换成 Cmd，Alt 换成 Opt）：
向右分屏 Ctrl+Shift++
向下分屏 Ctrl+Shift+-
切换分屏方向 Ctrl+Shift+L
均分面板 Ctrl+Shift+Z
在面板之间移动 Alt+方向键
放大 / 缩小字号 Ctrl++ / Ctrl+-
保存布局：命令中心搜"保存工作区 Recipe"

本期用到的进度循环命令：
for f in data/fastq/*.fastq; do echo "[$(date +%T)] QC $(basename $f) ... ok"; sleep 2; done

你平时开几个终端窗口？评论区晒晒你的布局。
