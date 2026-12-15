# T02 关错分屏，撤销能找回什么

[BV179UNzHE8j](https://www.bilibili.com/video/BV179UNzHE8j/) · [完整合集](https://space.bilibili.com/249108235/lists/8423637?type=season) · [分镜](script.md) · [投稿材料](publish.md)

用两个本地终端验证布局、工作目录和旧输出分别能不能回来。再把常用的布局保存成工作区。

在空白练习窗口操作，不要关闭正在运行任务的终端。示例使用默认快捷键。

## 跟练步骤

- [00:00　找回右边那个终端](https://www.bilibili.com/video/BV179UNzHE8j/?t=0)
- [00:34　两份标记分清焦点](https://www.bilibili.com/video/BV179UNzHE8j/?t=34)
- [02:21　关闭之前做个预测](https://www.bilibili.com/video/BV179UNzHE8j/?t=141)
- [03:24　撤销之后逐项检查](https://www.bilibili.com/video/BV179UNzHE8j/?t=204)
- [04:46　想明天接着用这套布局](https://www.bilibili.com/video/BV179UNzHE8j/?t=286)

## 随手练

```text
左边输入 echo LEFT，右边依次输入 cd ..、pwd 和 echo RIGHT。只关闭空闲的右面板。在同一窗口按 Ctrl+Shift+U，Mac 用 Cmd+Shift+U，再核对目录与旧输出。
```

<details><summary>核对练习结果</summary>

测试时只关闭空闲的本地分屏。撤销可恢复布局与目录，原进程、旧输出不会回来。关掉整个窗口会清空该窗口的记录。

</details>

[核对操作和快捷键](../../../README.zh-CN.md#键盘快捷键)

原始操作画面来自 WispTerm 1.48.0 的 macOS 演示环境。画面右上角注明「操作示意」时为教学图解。按键说明按本仓库 1.49.0 默认绑定编写，未在 Windows 上重新实机录制。
