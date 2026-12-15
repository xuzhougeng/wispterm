# E01 发布信息

- **BV 号**：[BV18sUAzYEJt](https://www.bilibili.com/video/BV18sUAzYEJt)（解说版）
- **发布日期**：2026-12-14 投稿
- **合集**：第一季 入门篇：不用 AI，先把终端用顺
- **投稿时的实际设置**：分区 科技数码；创作声明 含 AI 生成内容（旁白为合成语音）；封面用视频开头的同屏画面；标签 WispTerm、Linux、终端、RNA-seq、科研工具、生信入门、生信、教程（"生物信息学"是话题专用标签，不能手动添加）；尚未加入合集

## 标题

【WispTerm 生信入门 第 1 期】装好终端，点一下路径就能看火山图

备选：

- 【WispTerm 生信入门 第 1 期】不会命令行也能上手：三个入口认识你的新终端
- 做生信别再把图下载到本地看了｜WispTerm 入门第 1 期

## 封面文案

主标题：点一下就看图
副标题：给生物学家的终端课 · 第 1 期

封面画面用 `images/08-file-explorer.jpg`（终端、火山图、差异基因表、文件浏览器同屏）。

## 简介

分析跑完想看一眼火山图，不用再下载到本地。
这一期装好 WispTerm，认识命令中心、新建会话、文件浏览器三个入口，学会在终端里直接预览图片、表格和 PDF。
不需要服务器，不需要 AI，不需要会命令行，一台 Windows 或 Mac 电脑就可以跟着做。

分章（实录版，按口播稿估算，成片后调整）：
00:00 点一下路径就看图
00:15 这一期做什么
00:35 下载和安装
01:15 准备练习项目
01:45 进入项目：cd 和 ls
02:25 看一眼 fastq
03:40 入口一：命令中心
04:25 入口二：新建会话
05:10 按住 Ctrl 点路径，预览火山图和差异基因表
06:40 入口三：文件浏览器
07:20 设置：中文界面、主题和字号
08:00 回顾与下期预告

分章（解说版：截图加旁白，时长 4 分 36 秒）：
00:00 点一下路径就看图
00:13 这一期做什么
00:28 下载和安装
00:46 准备练习项目
01:05 进入项目：cd 和 ls
01:34 看一眼 fastq
02:04 入口一：命令中心
02:27 入口二：新建会话
02:51 按住 Ctrl 点路径，预览火山图
03:11 再点一下，看差异基因表
03:26 入口三：文件浏览器
03:44 设置：中文界面、主题和字号
04:01 回顾
04:26 下期预告

图文版和练习数据：https://github.com/xuzhougeng/wispterm/tree/main/tutorials
下载 WispTerm：https://github.com/xuzhougeng/wispterm/releases/latest

## 标签

WispTerm、生物信息学、Linux、终端、RNA-seq、科研工具、生信入门

## 置顶评论

练习数据在仓库的 tutorials/demo-data/rnaseq-demo，全部是模拟数据，不到 300 KB。

本期用到的命令：
cd ~/rnaseq-demo
ls
head -4 data/fastq/ctrl_rep1.fastq
bash scripts/01_fastq_stats.sh
ls results/*

本期快捷键（Mac 把 Ctrl 换成 Cmd，Alt 换成 Opt）：
命令中心 Ctrl+Shift+P
新建会话 Ctrl+Shift+T
文件浏览器 Ctrl+Shift+Alt+E
设置 Ctrl+,
预览文件：按住 Ctrl 点击路径

下一期：连上课题组服务器。你们现在用什么连服务器？评论区说说最烦的一点。
