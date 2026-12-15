# E09 发布信息 · 跟练版

- **B 站**　[BV1ecUKz2EkV](https://www.bilibili.com/video/BV1ecUKz2EkV/) · 原 BV 换稿 · 2026-12-15（北京时间）
- **合集**　[WispTerm 生信入门](https://space.bilibili.com/249108235/lists/9810425?type=season) · 09 让 Agent 统计样本，先审再写
- **时长**　播放器 05:20 · 本地成片 05:19（四舍五入）
- **投稿设置**　科技数码 · 含 AI 生成内容（MiniMax 合成旁白）
- **封面**　AI 要改文件 / 该按哪个键（本地 e09-cover.jpg）

## 标题

【WispTerm 生信入门 第 9 期】让 Agent 统计样本，先审再写

## 简介

```text
用六个模拟文件练习审核工具请求。遇到错误路径先拒绝，再用已有脚本独立核对表格。
需要 E07 的副驾、已启用工具的配置和 rnaseq-demo 练习副本。权限选 Ask，项目路径换成自己的绝对路径。
演示基于 WispTerm 1.48.0，使用模拟项目和 AI 合成旁白。

00:00 这条请求你会同意吗
00:26 从绝对路径写起
01:39 逐条看工具请求
03:05 写入之前和之后
03:39 不靠同一份回答验收
04:32 回顾与下期预告

练习数据 https://github.com/xuzhougeng/wispterm/tree/main/tutorials/demo-data/rnaseq-demo
下载 WispTerm https://github.com/xuzhougeng/wispterm/releases/latest

在【练习副本绝对路径】内，只读取 data/fastq 中的模拟文件，按样本统计记录数、平均读长和平均碱基质量值（Phred+33）。先列计划，确认后只新建 results/qc_summary.md。若文件已存在就停下。不要安装、删除、移动或覆盖文件。
核对值为 6 个样本，各 40 条，平均长度 60。
```

## 标签

WispTerm、Linux、终端、生信入门、科研工具、Agent、FASTQ、数据核对

## 已置顶评论

```text
跟练提问模板（00:30）
把【练习副本绝对路径】换成自己的练习目录，权限选 Ask。
在【练习副本绝对路径】内，只读取 data/fastq 中的模拟文件，按样本统计记录数、平均读长和平均碱基质量值（Phred+33）。先列计划，确认后只新建 results/qc_summary.md。若文件已存在就停下。不要安装、删除、移动或覆盖文件。
核对值为 6 个样本，各 40 条，平均长度 60。
项目自带脚本只核对记录数和平均读长。ctrl_rep1 的平均碱基质量约为 32.86。
```
