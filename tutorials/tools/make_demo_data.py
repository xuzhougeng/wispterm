#!/usr/bin/env python3
"""Generate the simulated RNA-seq demo project used by every tutorial episode.

All numbers are SIMULATED from a fixed seed. Nothing here is real experimental
data; a handful of well-known Arabidopsis heat-shock genes are used only so the
tables and plots look familiar to a biologist.

Usage (run from the repository root, any OS, standard library only):

    python3 tutorials/tools/make_demo_data.py

It rewrites the text files under tutorials/demo-data/rnaseq-demo/. The figures
(results/volcano.png, results/figures.pdf) are produced by the demo project's
own R script:

    cd tutorials/demo-data/rnaseq-demo && Rscript scripts/plot_volcano.R
"""

from __future__ import annotations

import math
import os
import random

SEED = 20261214
ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "demo-data", "rnaseq-demo")

SAMPLES = [
    ("ctrl_rep1", "control", 1),
    ("ctrl_rep2", "control", 2),
    ("ctrl_rep3", "control", 3),
    ("heat_rep1", "heat", 1),
    ("heat_rep2", "heat", 2),
    ("heat_rep3", "heat", 3),
]

# Well-known heat-responsive genes, used as recognizable "top hits".
# (gene_id, symbol, simulated log2 fold change)
KNOWN_UP = [
    ("AT2G26150", "HSFA2", 7.9),
    ("AT5G12020", "HSP17.6II", 7.4),
    ("AT1G74310", "HSP101", 6.8),
    ("AT4G27670", "HSP21", 6.5),
    ("AT3G12580", "HSP70-4", 5.9),
    ("AT5G52640", "HSP90.1", 5.6),
    ("AT3G09640", "APX2", 5.1),
    ("AT3G24500", "MBF1C", 4.7),
    ("AT5G05410", "DREB2A", 3.9),
    ("AT2G47180", "GOLS1", 3.6),
]

N_GENES = 200
READS_PER_SAMPLE = 40
READ_LENGTH = 60


def write(path: str, text: str) -> None:
    full = os.path.join(ROOT, path)
    os.makedirs(os.path.dirname(full), exist_ok=True)
    # newline="\n" keeps the files identical on Windows and macOS.
    with open(full, "w", encoding="utf-8", newline="\n") as handle:
        handle.write(text)


def simulate_genes(rng: random.Random):
    """Return a list of dicts: gene_id, symbol, base_mean, lfc."""
    genes = []
    used = {gene_id for gene_id, _, _ in KNOWN_UP}
    for gene_id, symbol, lfc in KNOWN_UP:
        genes.append({"gene_id": gene_id, "symbol": symbol, "base": rng.uniform(20, 150), "lfc": lfc})
    while len(genes) < N_GENES:
        gene_id = "AT%dG%05d" % (rng.randint(1, 5), rng.randrange(1000, 68000, 10))
        if gene_id in used:
            continue
        used.add(gene_id)
        roll = rng.random()
        if roll < 0.12:
            lfc = rng.uniform(1.2, 4.0)
        elif roll < 0.22:
            lfc = -rng.uniform(1.2, 3.5)
        else:
            lfc = rng.gauss(0.0, 0.35)
        genes.append({"gene_id": gene_id, "symbol": "-", "base": math.exp(rng.uniform(2.5, 8.5)), "lfc": lfc})
    return genes


def simulate_counts(rng: random.Random, genes):
    for gene in genes:
        counts = []
        for _, condition, _ in SAMPLES:
            # base is the control-level mean; heat samples are shifted by lfc.
            mean = gene["base"] * (2 ** gene["lfc"] if condition == "heat" else 1.0)
            noisy = mean * math.exp(rng.gauss(0.0, 0.18))
            counts.append(max(0, int(round(noisy))))
        gene["counts"] = counts


def simulate_stats(rng: random.Random, genes):
    """Derive DESeq2-looking columns from the simulated counts."""
    for gene in genes:
        ctrl = gene["counts"][:3]
        heat = gene["counts"][3:]
        mean_ctrl = sum(ctrl) / 3 + 0.5
        mean_heat = sum(heat) / 3 + 0.5
        lfc = math.log2(mean_heat / mean_ctrl)
        base_mean = (sum(ctrl) + sum(heat)) / 6
        lfc_se = 0.42 + 2.5 / math.sqrt(base_mean + 1) + rng.uniform(0.0, 0.08)
        z = abs(lfc) / lfc_se
        pvalue = max(math.erfc(z / math.sqrt(2)), 1e-300)
        gene.update({"lfc_obs": lfc, "base_mean": base_mean, "lfc_se": lfc_se, "pvalue": pvalue})
    # Benjamini-Hochberg adjustment.
    ranked = sorted(genes, key=lambda g: g["pvalue"])
    running = 1.0
    for rank in range(len(ranked), 0, -1):
        gene = ranked[rank - 1]
        running = min(running, gene["pvalue"] * len(ranked) / rank)
        gene["padj"] = running
    for gene in genes:
        if gene["padj"] < 0.05 and gene["lfc_obs"] >= 1:
            gene["regulation"] = "up"
        elif gene["padj"] < 0.05 and gene["lfc_obs"] <= -1:
            gene["regulation"] = "down"
        else:
            gene["regulation"] = "ns"


def fastq_text(rng: random.Random, sample: str) -> str:
    lines = []
    for index in range(1, READS_PER_SAMPLE + 1):
        seq = "".join(rng.choice("ACGT") for _ in range(READ_LENGTH))
        # Quality drops toward the 3' end, as in real Illumina reads.
        qual = "".join(
            chr(33 + max(2, min(40, int(rng.gauss(38 - 14 * (pos / READ_LENGTH) ** 2, 2.5)))))
            for pos in range(READ_LENGTH)
        )
        lines += ["@%s.%d simulated read" % (sample, index), seq, "+", qual]
    return "\n".join(lines) + "\n"


README = """# rnaseq-demo：拟南芥热胁迫 RNA-seq 演示项目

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
"""

FASTQ_STATS = """#!/usr/bin/env bash
# 统计 data/fastq/ 下每个样本的 reads 数和平均读长。
set -euo pipefail

cd "$(dirname "$0")/.."

printf 'sample\\treads\\tmean_length\\n'
for fq in data/fastq/*.fastq; do
  sample=$(basename "$fq" .fastq)
  awk -v sample="$sample" 'NR % 4 == 2 { n++; total += length($0) }
    END { printf "%s\\t%d\\t%.1f\\n", sample, n, total / n }' "$fq"
done
"""

PLOT_R = """#!/usr/bin/env Rscript
# 根据 results/deg.csv 绘制火山图，并输出一份两页的 PDF。
# 只用 base R，不需要额外安装 R 包。在项目根目录运行：
#   Rscript scripts/plot_volcano.R

deg <- read.csv("results/deg.csv", stringsAsFactors = FALSE)
counts <- read.delim("results/counts.tsv", row.names = 1, check.names = FALSE)

colors <- c(up = "#d1495b", down = "#2e86ab", ns = "#b8b8b8")

draw_volcano <- function() {
  y <- -log10(deg$padj)
  par(mar = c(4.5, 4.8, 3, 1), las = 1)
  plot(deg$log2FoldChange, y,
       pch = 19, cex = 0.9, col = colors[deg$regulation],
       xlab = "log2 fold change (heat / control)",
       ylab = "-log10 adjusted p-value",
       main = "Heat stress vs control (simulated data)")
  abline(v = c(-1, 1), h = -log10(0.05), lty = 2, col = "grey50")
  top <- deg[deg$symbol != "-", ]
  text(top$log2FoldChange, -log10(top$padj),
       labels = top$symbol, pos = 2, cex = 0.75, font = 3)
  legend("topleft", bty = "n", pch = 19, col = colors,
         legend = sprintf("%s (%d)", names(colors), as.integer(table(factor(deg$regulation, names(colors))))))
}

draw_correlation <- function() {
  corr <- cor(log2(as.matrix(counts) + 1))
  par(mar = c(6, 6, 3, 1), las = 2)
  image(seq_len(ncol(corr)), seq_len(nrow(corr)), corr,
        col = hcl.colors(50, "YlOrRd", rev = TRUE), axes = FALSE,
        xlab = "", ylab = "", main = "Sample correlation (simulated data)")
  axis(1, seq_len(ncol(corr)), colnames(corr), tick = FALSE)
  axis(2, seq_len(nrow(corr)), rownames(corr), tick = FALSE)
  text(row(corr), col(corr), sprintf("%.2f", corr), cex = 0.8)
}

png("results/volcano.png", width = 1400, height = 1100, res = 180)
draw_volcano()
invisible(dev.off())

pdf("results/figures.pdf", width = 7, height = 5.5)
draw_volcano()
draw_correlation()
invisible(dev.off())

cat("已写出 results/volcano.png\\n")
cat("已写出 results/figures.pdf\\n")
"""


def main() -> None:
    rng = random.Random(SEED)
    genes = simulate_genes(rng)
    simulate_counts(rng, genes)
    simulate_stats(rng, genes)

    write("README.md", README)

    rows = ["sample\tcondition\treplicate\tfastq"]
    for sample, condition, replicate in SAMPLES:
        rows.append("%s\t%s\t%d\tdata/fastq/%s.fastq" % (sample, condition, replicate, sample))
        write("data/fastq/%s.fastq" % sample, fastq_text(rng, sample))
    write("data/samples.tsv", "\n".join(rows) + "\n")

    by_id = sorted(genes, key=lambda g: g["gene_id"])
    rows = ["gene_id\t" + "\t".join(sample for sample, _, _ in SAMPLES)]
    for gene in by_id:
        rows.append(gene["gene_id"] + "\t" + "\t".join(str(count) for count in gene["counts"]))
    write("results/counts.tsv", "\n".join(rows) + "\n")

    rows = ["gene_id,symbol,baseMean,log2FoldChange,lfcSE,pvalue,padj,regulation"]
    for gene in sorted(genes, key=lambda g: g["padj"]):
        rows.append(
            "%s,%s,%.1f,%.3f,%.3f,%.3e,%.3e,%s"
            % (
                gene["gene_id"],
                gene["symbol"],
                gene["base_mean"],
                gene["lfc_obs"],
                gene["lfc_se"],
                gene["pvalue"],
                gene["padj"],
                gene["regulation"],
            )
        )
    write("results/deg.csv", "\n".join(rows) + "\n")

    write("scripts/01_fastq_stats.sh", FASTQ_STATS)
    write("scripts/plot_volcano.R", PLOT_R)

    up = sum(1 for gene in genes if gene["regulation"] == "up")
    down = sum(1 for gene in genes if gene["regulation"] == "down")
    print("wrote %s (%d genes: %d up, %d down)" % (os.path.normpath(ROOT), len(genes), up, down))


if __name__ == "__main__":
    main()
