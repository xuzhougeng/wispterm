# T06 终端开了一排，怎样把日志换到大窗

[BV13KUKzVEaW](https://www.bilibili.com/video/BV13KUKzVEaW/) · [完整合集](https://space.bilibili.com/249108235/lists/8423637?type=season) · [分镜](script.md) · [投稿材料](publish.md)

给标签起名和排序，再把挤在小格里的日志换到大格。用三行输出检验你移动的是标签、面板还是焦点。

只需 WispTerm 和本地 PowerShell 或 Mac 终端。请另开空窗口练习，使用默认按键。

## 跟练步骤

- [00:00　让日志占据左边的大格](https://www.bilibili.com/video/BV13KUKzVEaW/?t=0)
- [00:28　先给两张标签起名字](https://www.bilibili.com/video/BV13KUKzVEaW/?t=28)
- [01:59　让常用项目排在第一位](https://www.bilibili.com/video/BV13KUKzVEaW/?t=119)
- [02:54　把日志从小格换到大格](https://www.bilibili.com/video/BV13KUKzVEaW/?t=174)
- [04:27　长行看不全，再换个方向](https://www.bilibili.com/video/BV13KUKzVEaW/?t=267)

![大格显示 LOG，小格显示 WEB](images/01-lesson.jpg)

## 先分清拖动的是哪一层

| 鼠标从哪开始 | 动作 | 看哪里确认 |
| --- | --- | --- |
| 左侧标签名 | 左键上下拖 | 网站排到草稿前，Alt+1（Mac 用 Option+1）跳到网站 |
| 分隔线 | 左右拖 | 宽度变化，两行输出仍在各自那边 |
| 日志终端内部 | Alt（Mac 用 Option）加左键拖向网页面板 | 目标高亮，松手后两个终端互换位置 |

和 [Ghostty 的 goto_tab、goto_split](https://github.com/ghostty-org/ghostty/blob/main/src/input/Binding.zig) 一样，切换标签和切换面板是两种动作。遇到多层分屏时，切换方向只会影响当前面板所在的那一组分屏。

## 随手练

1. 在第一个本地终端运行 `echo NOTE`。右击侧栏标签，改名为「草稿」。
2. 按 `Ctrl+Shift+T`（Mac 用 `Cmd+Shift+T`）新建本地会话，运行 `echo WEB`，改名为「网站」。把「网站」拖到侧栏最上方。
3. 在「网站」里按 `Ctrl+Shift+P`（Mac 用 `Cmd+Shift+P`）打开命令中心，选「向右分屏」。在右边运行 `echo LOG`，把分隔线往右拖，让左边更宽。
4. 保持两边的宽度不变，想办法把 `LOG` 换到左边。再用 `Ctrl+Shift+L` 切换方向，`Ctrl+Shift+Z` 均分面板（Mac 把 Ctrl 换成 Cmd）。

<details><summary>核对练习结果</summary>

先拖侧栏里的「网站」到第一行，再按住 Alt（Mac 用 Option）从日志面板内部拖到网页面板。大格应出现 LOG，小格显示 WEB。切到第二张，NOTE 仍在。最后回第一张切换布局，检查上方 LOG、下方 WEB。

</details>

[核对操作和快捷键](../../../docs/tabs-panels.md)

## 制作信息

2026-12-14 制作。讲解依据 WispTerm 1.49.0 仓库代码及默认配置，MiniMax 普通话合成旁白。配图取自本期教学示意。新建会话、命令中心或设置的界面局部来自 1.48.0 的 macOS 演示环境。未在 Windows 上重新录制。
