#!/usr/bin/env bash
# 统计 data/fastq/ 下每个样本的 reads 数和平均读长。
set -euo pipefail

cd "$(dirname "$0")/.."

printf 'sample\treads\tmean_length\n'
for fq in data/fastq/*.fastq; do
  sample=$(basename "$fq" .fastq)
  awk -v sample="$sample" 'NR % 4 == 2 { n++; total += length($0) }
    END { printf "%s\t%d\t%.1f\n", sample, n, total / n }' "$fq"
done
