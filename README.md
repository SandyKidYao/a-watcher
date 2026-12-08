<p align="center">
  <img src="docs/images/app-icon.png" width="128" alt="a-watcher 图标">
</p>

<h1 align="center">a-watcher</h1>

<p align="center">
  住在菜单栏里的 AI 编程助手看板。<br>
  一眼看清 Codex、Claude Code、Pi 和 DeepSeek Harness 谁在干活、谁在等你、今天用了多少、额度还剩多少。
</p>

<p align="center">
  <a href="../../releases/latest">下载最新版本</a> · macOS 14+ · Apple Silicon
</p>

<p align="center">
  <img src="docs/images/home.png" width="320" alt="浅色模式下的会话面板">
  &nbsp;&nbsp;
  <img src="docs/images/home-dark.png" width="320" alt="深色模式下的会话面板">
</p>

## 为什么需要它

同时开着好几个 Agent 时，最常见的问题是：哪个还在跑？哪个卡在等我批准？额度会不会突然用完？
a-watcher 把这些答案收进菜单栏的一个小图标里，不用来回切窗口翻终端。

## 功能

**菜单栏实时状态**
有 Agent 在工作时，图标显示正在工作的会话数和一段持续的波形动效；全部完成后留下一个勾和未读点，打开面板即清除。

<p>
  <img src="docs/images/wave-working.png" height="22" alt="工作中图标">
  &nbsp;工作中&nbsp;&nbsp;&nbsp;
  <img src="docs/images/wave-completed.png" height="22" alt="完成图标">
  &nbsp;已完成
</p>

**一个面板看全部会话**
Codex、Claude Code、Pi 和 DeepSeek Harness 的近期会话按项目列出，状态一目了然：正在工作、等待批准、等待输入、本轮完成。可以按 Agent 筛选，点开查看详情。

**账户额度一眼可见**
面板底部的圆环显示每个账户最低的剩余百分比，包括 5 小时、7 天和 Fable 等模型窗口。悬停可看对应窗口和百分比，点击可看各窗口的明细与重置时间。未登录、查询失败或没有可用百分比时，该 Agent 的圆环会隐藏。菜单栏图标各形态的含义见面板里的帮助页。

<p align="center">
  <img src="docs/images/detail.png" width="320" alt="详情页">
  &nbsp;&nbsp;
  <img src="docs/images/help.png" width="320" alt="帮助页">
</p>

**今日用量与年度热力图**
底部数字是这台 Mac 今天各 Agent 的 token 合计。点开即是全年热力图，可按天查看各 Agent 的用量明细。

<p align="center">
  <img src="docs/images/history.png" width="680" alt="年度用量热力图">
</p>

**轻、安静、省电**
原生 macOS 应用，不带额外的后台助手进程。开启"减少动态效果"、低电量或屏幕休眠时，动效自动静止。

**应用内更新**
从 0.7.0 开始，使用 Sparkle 每天自动检查新版本，确认后下载、验签、安装并重新打开应用。菜单栏图标右键菜单提供“检查更新…”和“自动检查更新”开关。更新清单与安装包来自 GitHub Releases，均须通过签名校验。旧版本需先手动安装一次带更新功能的版本。

## 安装

1. 在 [Releases](../../releases/latest) 下载 `a-watcher-*-macos-arm64.zip` 并解压。
2. 把 `a-watcher.app` 拖进"应用程序"文件夹。
3. 首次打开时，在应用上右键 → **打开**，或在"系统设置 → 隐私与安全性"中点**仍要打开**。当前版本尚未经过 Apple 公证。

打开后 a-watcher 只出现在菜单栏，没有 Dock 图标。左键打开面板；右键或面板右下角的电源按钮可退出。

Codex 和 Claude Code 的账户额度来自这台 Mac 上已有的登录。Pi 的额度取决于模型服务商，DeepSeek Harness 没有 7 日额度窗口，二者不在底部显示额度环，点击历史用量页的 Agent 行可查看本机用量详情。版本号见面板帮助页底部。

### 使用 Pi

启动 a-watcher 后，默认会读取 `~/.pi/agent/sessions/` 的会话和用量。Pi 自定义目录可通过 `--pi-home` 或 `--pi-session-dir` 指定，也支持传给 a-watcher 进程的 `PI_CODING_AGENT_DIR` 和 `PI_CODING_AGENT_SESSION_DIR`。只有会话日志时，面板将 Pi 的实时状态显示为「状态待确认」。

要在菜单栏看到 Pi 工作、等待和完成，可在 Pi 1.5.2 或更新的 1.x 版本中加载应用随附的扩展。单次使用：

```sh
pi -e /Applications/a-watcher.app/Contents/Resources/Pi/a-watcher.ts
```

要为以后启动的会话启用，在 Pi 的扩展目录创建链接，然后在 Pi 中执行 `/reload`：

```sh
mkdir -p "${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/extensions"
ln -s /Applications/a-watcher.app/Contents/Resources/Pi/a-watcher.ts "${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}/extensions/a-watcher.ts"
```

应用放在其他位置时请替换上面的应用路径。扩展只为可持久化的 Pi 会话向本机发送状态。

### 使用 DeepSeek Harness

无需额外设置。a-watcher 读取 DeepSeek Harness 桌面版和命令行共用的 `~/.dsh/sessions/`，可用 `--dsh-home` 或传给 a-watcher 进程的 `DSH_HOME` 指定其他位置。会话日志默认经 Zstandard 压缩，a-watcher 用内置的官方 libzstd 解码器只读读取。状态来自日志中的轮次、工具调用、批准和提问事件；会话的 `session.lock` 不会被打开。

目前支持 v4 会话格式（含未压缩的 `compression: 'none'`）。只存在旧版本格式文件的会话，以及启用了 SQLite 会话后端的数据，会计为「未支持格式」并标记部分统计；在 DeepSeek Harness 中重新打开旧会话会生成 v4 文件。DeepSeek Harness 仍是开发者预览版，格式变化后可能需要更新 a-watcher。

## 隐私

- 所有统计都在本机完成，不上传你的会话内容。
- 只读取 Agent 自己留下的本地记录和现有登录状态，不修改、不重新登录。
- 额度查询只发往各 Agent 的官方服务，用的是你已有的登录。
- 本地只保存统计结果，不保存聊天正文或登录凭据。
- 自动更新只向 GitHub 检查和下载应用更新，不携带 Agent 登录凭据或会话数据，不开启 Sparkle 系统信息统计。

## 从源码构建

```sh
bash Scripts/build.sh
open build/a-watcher.app
```

需要 Swift 6 工具链。更多开发说明见 [`docs/`](docs/)。
自动更新的密钥、签名与发布准备见 [自动更新说明](docs/dev/auto-update.md)。应用通过 SwiftPM 固定引入 Sparkle 2.10.1，并内置官方 zstd 1.6.0 的解码源码（BSD 许可，见 `Sources/CZstd`），其他运行依赖均为系统框架。
