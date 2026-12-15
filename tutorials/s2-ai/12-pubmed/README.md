# E12 用 PubMed 核对论文编号

> **这一期解决什么**：想知道某个基因有没有人做过热胁迫，开浏览器、搜 PubMed、一篇篇点开看摘要。
> **学完能做到**：在副驾里用一句话检索 PubMed，拿到带 PMID 的文献清单和一句话结论，再自己核对原文。
> **需要准备**：E07 里配好的 AI；能访问 PubMed 的网络。
> **视频**　[第 12 期 · 05:26](https://www.bilibili.com/video/BV15cUKz2EVB/) · [完整合集](https://space.bilibili.com/249108235/lists/9810425?type=season) · [跟练分镜](script.md)

## 1. 直接问

打开 **新建会话 → 副驾**，把要查的内容说清楚：

```text
在 PubMed 上查一下拟南芥 HSFA2 和热胁迫记忆（heat stress memory）相关的研究，挑 3 篇最相关的，给出题目、年份、PMID 和一句话结论。
```

副驾会调用内置的 `pubmed` 工具检索，再根据摘要整理：

![图 1：副驾调用 pubmed 工具，列出 3 篇文献的题目、年份、PMID 和一句话结论](images/01-answer.jpg)

![图 2：后面还给了 2 篇备选文献](images/02-answer-more.jpg)

**看到什么算成功**：每篇都有题目、年份和 PMID。展开"N 个步骤"能看到它发给 PubMed 的检索式。

## 2. 一定要核对

AI 整理的结论来自摘要，可能不完整。用之前：

- 用 PMID 打开原文：`https://pubmed.ncbi.nlm.nih.gov/<PMID>/`。按住 `Ctrl`（`Cmd`）点击地址就能在 WispTerm 的浏览器面板里打开。
- 核对题目、年份是否对得上，结论是否和摘要一致。
- 写进论文的引用，以原文为准。

跟练只核对两条，其他候选留在文末。

1. 打开 [PMID 34103516](https://pubmed.ncbi.nlm.nih.gov/34103516/)，检查题名中是否出现 HSFA2/HSFA3 complexes，年份是否是 2021。
2. 再看 [PMID 37254211](https://pubmed.ncbi.nlm.nih.gov/37254211/) 的摘要。文中区分有记忆和无记忆的基因，因此「所有受热诱导的基因都有转录记忆」说过头了。记录下你在哪一段找到依据。

练习项目中的表达数据是模拟的，不能当作上述论文的实验结果。

## 3. 问得更好

- **说清楚物种、基因、条件**："拟南芥""HSFA2""热胁迫记忆"。
- **说清楚要几篇、要什么字段**："3 篇""题目、年份、PMID、一句话结论"。
- **追问**："把这 3 篇的方法整理成对照表"，"哪篇用了 ChIP-seq"。
- 结果满意，可以用 **导出副驾 Markdown 精简版** 存成笔记。

## 回顾

- 在副驾里直接说"在 PubMed 上查……"，它会调用 `pubmed` 工具。
- 要求它给出 PMID，方便核对。
- 结论来自摘要，引用前一定要看原文。

## 练习

1. 查一查你自己课题里一个关键基因最近三年的研究。
2. 让它把结果整理成"题目 / 物种 / 方法 / 结论"的表格。

## 常见问题

**现象**：说找不到文献。
**处理**：换英文关键词，或者放宽条件（去掉年份、物种限制）。

**现象**：给出的 PMID 打开是另一篇文章。
**处理**：不要用这条结果，让它重新检索并核对。这正是需要自己核对的原因。

## 附：演示中出现的文献

制作时在 PubMed 上核对过题目、年份和 PMID：

| PMID | 题目 | 期刊、年份 |
| --- | --- | --- |
| 34103516 | Heteromeric HSFA2/HSFA3 complexes drive transcriptional memory after heat stress in Arabidopsis | Nat Commun 2021，[doi:10.1038/s41467-021-23786-6](https://doi.org/10.1038/s41467-021-23786-6) |
| 37254211 | Genomic and epigenomic determinants of heat stress-induced transcriptional memory in Arabidopsis | Genome Biol 2023，[doi:10.1186/s13059-023-02970-5](https://doi.org/10.1186/s13059-023-02970-5) |
| 41230889 | Promoter and domain swap analysis delineates heat stress memory-specific determinants of heat shock factor HSFA2 | Plant Physiol 2025，[doi:10.1093/plphys/kiaf585](https://doi.org/10.1093/plphys/kiaf585) |
| 35705109 | Heat shock factor HSFA2 fine-tunes resetting of thermomemory via plastidic metalloprotease FtsH6 | J Exp Bot 2022，[doi:10.1093/jxb/erac257](https://doi.org/10.1093/jxb/erac257) |
| 30778176 | An H3K27me3 demethylase-HSFA2 regulatory loop orchestrates transgenerational thermomemory in Arabidopsis | Cell Res 2019，[doi:10.1038/s41422-019-0145-8](https://doi.org/10.1038/s41422-019-0145-8) |

## 下一期

第二季到这里结束。第三季讲多个 Agent 与远程协作。

---

**制作信息**：WispTerm 1.48.0 · macOS · 2026-12-15 · 截图由 Claude Computer Use 在隔离的演示环境
（`tutorials/tools/demo-env.sh`，演示 HOME 在 `/Users/Shared/wispterm-demo`）中实际操作截取，未合成、未修图，原始尺寸 1456×827。
演示里的对话用的模型是 `deepseek-flash`，通过作者本机的 Magpie 网关接入（所以配置名显示为 Magpie）；你按 E07 配好 DeepSeek 或其他服务后，操作完全一样，回答内容会有差别。
文献信息来自 PubMed。Windows 上没有实机走过这一期。
