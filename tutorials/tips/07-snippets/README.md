# T07 常用命令存一次，为什么有时会自己运行

[BV1teUNzNE3N](https://www.bilibili.com/video/BV1teUNzNE3N/) · [完整合集](https://space.bilibili.com/249108235/lists/8423637?type=season) · [分镜](script.md) · [投稿材料](publish.md)

做一个能按名字或描述搜索的命令片段，亲手对比插入文字和直接执行的区别。只用输出文字的 echo 做实验。

使用常规安装的 WispTerm、纯文本编辑器和一个空闲的本地终端。只在没有其他输入的提示符后测试。

## 跟练步骤

- [00:00　谁替我按了回车](https://www.bilibili.com/video/BV1teUNzNE3N/?t=0)
- [00:43　找到放片段的目录](https://www.bilibili.com/video/BV1teUNzNE3N/?t=43)
- [01:40　五行文件怎么写](https://www.bilibili.com/video/BV1teUNzNE3N/?t=100)
- [02:35　同一条片段，两种搜法](https://www.bilibili.com/video/BV1teUNzNE3N/?t=155)
- [03:49　改完不用重启](https://www.bilibili.com/video/BV1teUNzNE3N/?t=229)

![说明区有名称和描述，第五行才是命令](images/01-lesson.jpg)

## 直接下载插入版

[marker.md 示例](example/marker.md) 的最后一个字节是数字 7。保存原始文件，或复制下方五行到纯文本编辑器，使用 UTF-8 无 BOM。常规安装可以在下方指定的文件夹中创建此文件，已有同名文件时先换一个文件名。不要在远程会话、正在运行程序的终端或写到一半的命令后面试。

关闭再打开命令中心，快捷键为 `Ctrl+Shift+P`（Mac 用 `Cmd+Shift+P`）。如果明明没有多按回车，命令却直接执行，检查编辑器保存时是否自动添加了末尾换行。

## 随手练

把 `marker.md` 放进对应目录。

- Windows 用 `%APPDATA%\wispterm\snippets`
- Mac 用 `~/Library/Application Support/wispterm/snippets`

文件只含下面五行。

```text
---
name: mark7
description: deskcheck
---
echo CHECK7
```

先让光标停在数字 7 后面，确保文件末尾没有换行。打开命令中心搜 `mark7` 或 `deskcheck`，选中片段后观察提示符。清空输入行，在文件末尾加一个换行，保存后再试一次。

<details><summary>核对练习结果</summary>

文件里的 name 和 description 都能搜到同一个片段。保存后重新打开命令中心。单行末尾无换行时，字符会留在输入位置。加换行后通常会直接执行，多出独立的 CHECK7 和新的提示符。多行文本内部的换行也会被送出。

</details>

[核对操作和快捷键](../../../docs/configuration.md#command-snippets)

## 制作信息

2026-12-14 制作。讲解依据 WispTerm 1.49.0 仓库代码及默认配置，MiniMax 普通话合成旁白。配图取自本期教学示意。新建会话、命令中心或设置的界面局部来自 1.48.0 的 macOS 演示环境。未在 Windows 上重新录制。
