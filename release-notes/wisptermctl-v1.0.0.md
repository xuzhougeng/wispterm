# wisptermctl 1.0.0

`wisptermctl` controls WispTerm terminals from the command line, so that scripts
and coding agents can use them. This is its first release of its own, apart from
WispTerm, with its own version number. It replaces the `wisptermctl-v1.52.0.zip`
and older files that came with WispTerm releases.

## Control another computer without WispTerm on yours

`wisptermctl` now connects to the other computer by itself and sets up both
sides. Only the computer being controlled runs WispTerm.

On the computer to be controlled:

```sh
wisptermctl host enable --relay https://remote.example.com --access read
wisptermctl pair laptop          # the pairing code goes to the clipboard
```

On the computer you work from:

```sh
wisptermctl add ws --clipboard
wisptermctl --remote ws panes
```

- `host status` shows what is set up and what is missing. `host disable` and
  `unpair` take access away again.
- The [README](https://github.com/xuzhougeng/wispterm#control-another-computer)
  has two prompts that let a coding agent do this for you.
- With **write** access the other computer can run any command. Pair only
  computers you trust.

## Before you start

- The controlled computer needs WispTerm 1.50 or later on Windows or macOS, and
  both need a [relay](https://github.com/xuzhougeng/wispterm/blob/main/remote/README.md)
  you host yourself. Linux can control other computers but not be controlled.
- Restart WispTerm once after the first `host enable`.
- With WispTerm 1.51 or earlier, or a relay of that age, at most 4 commands can
  run on a device at once. Later versions allow 16.
- `wisptermctl` connects directly and does not use a proxy.
- Pairings made in WispTerm keep working.

Not tried yet: two physical computers, and remote control from Windows or Linux.
Please [report](https://github.com/xuzhougeng/wispterm/issues) what you find.

## 中文说明

`wisptermctl` 从这一版起独立发布，有自己的版本号，不再随 WispTerm 一起发布。

现在控制另一台电脑，手边这台只需要 `wisptermctl`，不用装 WispTerm。配对也全部用命令完成：被控制的电脑运行 `host enable` 和 `pair`，手边的电脑运行 `add`。也可以把 [README](https://github.com/xuzhougeng/wispterm/blob/main/README.zh-CN.md#控制另一台电脑) 里的两段 prompt 交给智能体来做。

- 被控制的电脑需要 WispTerm 1.50 或更新版本（Windows 或 macOS），第一次启用后要重启一次 WispTerm。
- 两台电脑通过你自己部署的中继连接。Linux 只能控制别的电脑，不能被控制。
- 被控制的 WispTerm 或中继是 1.51 及更早版本时，同时最多运行 4 条命令；之后的版本是 16 条。
- 拿到可写（write）权限的电脑能运行任意命令，只配对你信得过的电脑。
- 还没有在两台真实电脑之间试过，也没有在 Windows 和 Linux 上实际远程控制过。
