# T08 给侧栏换个快捷键，原来的按键还管用吗

[BV14eUNzNEvN](https://www.bilibili.com/video/BV14eUNzNEvN/) · [完整合集](https://space.bilibili.com/249108235/lists/8423637?type=season) · [分镜](script.md) · [投稿材料](publish.md)

用一行配置给标签侧栏换键，验证同一动作和同一按键发生冲突时谁会保留，再把原设置还原。

需要纯文本编辑器和一个空闲的本地窗口。先备份自己的配置，确认示例按键没有其他用途。无需修改系统快捷键。

## 跟练步骤

- [00:00　让侧栏听一组新按键](https://www.bilibili.com/video/BV14eUNzNEvN/?t=0)
- [00:46　只改自己能撤销的一行](https://www.bilibili.com/video/BV14eUNzNEvN/?t=46)
- [02:19　先测试，再猜旧按键](https://www.bilibili.com/video/BV14eUNzNEvN/?t=139)
- [03:38　没反应时怎么分辨](https://www.bilibili.com/video/BV14eUNzNEvN/?t=218)
- [05:13　收尾要能恢复原样](https://www.bilibili.com/video/BV14eUNzNEvN/?t=313)

![快捷键和动作之间写等号](images/01-lesson.jpg)

## 修改前后各测两次

1. 先用 `Ctrl+Shift+B`（Mac 用 `Cmd+Shift+B`）收起再打开标签侧栏。
2. 在本机备份原配置。先查 `toggle_sidebar`，再查 `alt+f8`。两者都没有自定义冲突才做这个练习。
3. 配置写法沿用 [Ghostty 的触发键和动作格式](https://github.com/ghostty-org/ghostty/blob/main/src/input/Binding.zig)。Mac 的 Option 在本例中也写作 `alt`。键盘使用媒体键时，可能还要按 Fn 才能发出 F8。
4. 焦点回到空闲终端，验证新快捷键。最后移除练习行并验证旧键恢复。不要使用 `keybind = clear`，它会清除整套默认绑定。

## 随手练

在命令中心搜「打开配置文件」。备份后，在原配置末尾另起一行，加入下面这条绑定。

```text
keybind = alt+f8=toggle_sidebar
```

保存后用 `Alt+F8`（Mac 用 `Option+F8`）切换两次，试试原来的组合键还能否收起侧栏。移除练习行，保存后验证 `Ctrl+Shift+B`（Mac 用 `Cmd+Shift+B`）恢复。

<details><summary>核对练习结果</summary>

自定义绑定会替换同一动作的原绑定。同一作用域、同样全局属性下，后写的规则也会占用同一组按键。恢复时只移除练习行，不要清空其他绑定。

</details>

[核对操作和快捷键](../../../docs/configuration.md#keyboard-shortcuts)

## 制作信息

2026-12-14 制作。讲解依据 WispTerm 1.49.0 仓库代码及默认配置，MiniMax 普通话合成旁白。配图取自本期教学示意。新建会话、命令中心或设置的界面局部来自 1.48.0 的 macOS 演示环境。未在 Windows 上重新录制。
