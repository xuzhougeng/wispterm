# rnaseq-demo：拟南芥热胁迫 RNA-seq 演示项目

> **全部为模拟数据**，由 `tutorials/tools/make_demo_data.py` 以固定随机种子生成，
> 只用于 WispTerm 教程演示，不能用于任何生物学结论。

## 实验设计

| 分组 | 处理 | 重复数 |
| --- | --- | --- |
| control | 22 °C | 3 |
| heat | 37 °C，1 小时 | 3 |

## 目录结构

- `data/samples.tsv`：样本信息表
- `data/fastq/`：6 个样本的测序数据（每个样本只保留 40 条 reads）
- `results/counts.tsv`：基因表达矩阵（200 个基因 × 6 个样本）
- `results/deg.csv`：差异表达分析结果
- `results/volcano.png`：火山图
- `results/figures.pdf`：两页图（火山图、样本相关性热图）
- `scripts/01_fastq_stats.sh`：统计每个样本的 reads 数
- `scripts/plot_volcano.R`：根据 `results/deg.csv` 重新绘图

## 快速开始

```bash
bash scripts/01_fastq_stats.sh
Rscript scripts/plot_volcano.R
```

## 结果摘要

差异基因阈值为 `padj < 0.05` 且 `|log2FoldChange| >= 1`。
上调最显著的基因包括 *HSFA2*、*HSP17.6II*、*HSP101* 等热激相关基因。
