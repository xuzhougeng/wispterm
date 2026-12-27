# wisptermctl 1.1.0

This version can close panes, can have a command started again after WispTerm
restarts, and can use a relay that only lets in computers with its key.

**All three need a WispTerm later than 1.52.0** on the computer whose panes you
control. With 1.52.0 or earlier, everything from `wisptermctl` 1.0.0 keeps
working, `close` answers `invalid request`, and a `--persist` command runs once,
with a warning that it will not start again.

## Close a pane

```sh
wisptermctl close -t tests
```

- It closes the pane and ends whatever runs in it, without asking.
- Closing the only pane of a tab closes the tab. The last pane of a window stays
  open, and the command exits 1.
- On another computer (`--remote`) it needs **write** access.

## Start a command again after a restart

```sh
wisptermctl run --persist --label server --cwd ~/site -- npm run dev
```

WispTerm starts the command again, from the beginning, each time it opens, until
you close the pane. The pane keeps its place, its label and its directory.
`spawn` with a command takes `--persist` too.

- It needs `restore-tabs-on-startup = true`. Without it the request is refused
  and nothing starts.
- Do not use it for a command that must not be repeated, such as a deployment or
  a deletion.
- The command line is saved as plain text. Keep passwords and tokens out of it.
- The layout is saved when the last window closes normally. After a crash or a
  forced quit the command does not come back.

The [guide](https://github.com/xuzhougeng/wispterm/blob/main/docs/agent-control.md#start-a-command-again-after-a-restart)
has the details.

## Use a relay with a key

A relay on the internet can now be given a `RELAY_KEY`. Computers without it are
refused, so strangers cannot use your traffic. Copy the key to the clipboard and
run, on the computer to be controlled:

```sh
wisptermctl host enable --relay https://remote.example.com --relay-key clipboard
wisptermctl pair laptop --replace
```

The pairing code hands the key on. `wisptermctl` 1.0.0 and WispTerm 1.52.0
cannot send a key, so update every computer before you set one. The
[relay guide](https://github.com/xuzhougeng/wispterm/blob/main/remote/README.md#keep-others-off-your-relay)
has the steps for the relay, which must be updated too.

Not tried yet: `close` or `--persist` on Windows, or on another computer with
`--remote`. Please [report](https://github.com/xuzhougeng/wispterm/issues) what
you find.

## 中文说明

这一版可以关闭 pane，可以让命令在 WispTerm 重启后重新运行，也支持设了口令的中继。

**这三项功能都需要被控制的电脑运行 1.52.0 之后的 WispTerm。** 在 1.52.0 及更早版本上，`wisptermctl` 1.0.0 的功能照常可用，但 `close` 会返回 `invalid request`，`--persist` 的命令只运行一次，并提示重启后不会再运行。

- `wisptermctl close -t <目标>` 直接关闭 pane 并结束其中的程序，不再询问。窗口里的最后一个 pane 不会被关闭。用 `--remote` 关闭另一台电脑上的 pane，需要可写（write）权限。
- `wisptermctl run --persist -- <命令>` 在每次重启 WispTerm 后从头重新运行这条命令，直到你关闭这个 pane。需要开启 `restore-tabs-on-startup`。
- 不要把 `--persist` 用在不能重复执行的命令上，例如部署或删除。
- 命令行以明文保存，不要写入密码或令牌。
- 只有正常退出时才会保存布局，崩溃或强制退出后命令不会恢复。
- 中继可以设置口令（`RELAY_KEY`），没有口令的电脑连不上，别人就用不了你的流量。先把口令复制到剪贴板，在被控制的电脑上运行 `wisptermctl host enable --relay <中继地址> --relay-key clipboard`，再用 `wisptermctl pair <名字> --replace` 重新配对，配对码会带上口令。`wisptermctl` 1.0.0 和 WispTerm 1.52.0 发不出口令，设置之前请先更新中继和每台电脑。
- `close` 和 `--persist` 还没有在 Windows 上试过，也没有配合 `--remote` 试过。
