#!/usr/bin/env Rscript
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

cat("已写出 results/volcano.png\n")
cat("已写出 results/figures.pdf\n")
