# DeepSeek Harness 接入调研 · 2026-12-07

结论：DeepSeek Harness（dsh）的会话日志足以提供本机用量和实时状态，不需要 dsh 插件。主要障碍是日志默认用 Zstandard 压缩，macOS 系统框架不提供 zstd。经用户授权，内置官方 libzstd 1.6.0 的解码源码。

**证据范围。** 上游源码 `deepseek-ai/deepseek-harness` @ da0d984（0.2.3-alpha.4），本机 Desktop 0.2.2-rc.5 的 `~/.dsh`，含 5 个 v4 会话和 2 个 v0 会话。本机日志只统计字段名、事件计数和 token 数，不输出正文；未读取 `.credentials.yaml`。

| 能力 | 结论与边界 |
|---|---|
| 目录 | `$DSH_HOME`（默认 `~/.dsh`）`/sessions/--<规范化 cwd>--/<编码 id>/`，桌面版与 CLI/Web 共用。同目录可能并存多个版本：`session.jsonl[.zstd]` 为 v0，`session.vN.jsonl[.zstd]` 为 vN。dsh 只在以写方式打开时迁移，生成新版本文件，旧文件保持不变。读者应取最高版本。 |
| 编码 | 默认 `compression: 'zstd'`：每批（≤200 ms）调用 Node `zstdCompress` 生成一个带校验和、可独立解码的帧，fsync 后追加，不改写已提交内容。崩溃可能留下撕裂的尾帧，dsh 下次写入前截断重写。`'none'` 为明文 JSONL。可选 SQLite 后端位于 `.segments/sessions.sqlite`。 |
| 头与事件 | 头为 `{type:"session", version:4, id, createdAt, cwd, isSeeded, parentSession?, origin?}`，之后每行 `{type, seq, time(ms), data}`。cwd 变化记为 `workspace-root/change` 事件，头不变。 |
| 用量 | `assistant/message.data.usage` 每次模型调用一条：`inputTokens` 不含缓存，另有 `cacheReadTokens`、`cacheWriteTokens`、`outputTokens`、可选 `reasoningTokens` 和 `totalTokens`。本机 31/31 条满足：总量 = 四项之和。`compaction/summary.usage` 另计。标题生成和联网搜索不记 usage。 |
| fork | 子会话把父会话的事件原样复制进自己的文件，seq、time 和 `message.id` 都不变，并以 `session/end-seed {inherited:true}` 收尾。普通会话也会出现不带 `inherited` 的 end-seed，不能据此切分。 |
| 状态 | `turn/start`、`step/start`、`tool/call`、`tool/result`、`approval/asked`、`approval/decided`，以及 `turn/end.reason.kind`（completed / aborted / blocked / error / max-tokens / interrupted / forked）。`ask_user_question` 工具调用表示等待用户回答。`session.lock` 是持有写句柄的 flock，不表示正在运行，也不应触碰。 |
| 额度 | 只有 DeepSeek 平台钱包余额（需读取 dsh 凭据），没有 7 日窗口。未获授权读取 dsh 凭据，因此显示虚线环。 |
| 稳定性 | 上游 README 声明为开发者预览版，会有破坏兼容的变化。v0→v4 均在 2026-09 完成，v4 自 0.2.0-rc.2 定稿，此后多次同版本增补。 |

上游依据：[persistence-jsonl README](https://github.com/deepseek-ai/deepseek-harness/blob/main/packages/session/session-persistence-jsonl/README.md)、[home-paths](https://github.com/deepseek-ai/deepseek-harness/blob/main/packages/util/home-paths/src/index.ts)、[会话类型](https://github.com/deepseek-ai/deepseek-harness/blob/main/packages/core/session/src/types.ts)、[fork](https://github.com/deepseek-ai/deepseek-harness/blob/main/packages/core/session/src/fork.ts)、[品牌指南](https://github.com/deepseek-ai/deepseek-harness/blob/main/BRAND_GUIDELINES.md)。zstd：[v1.6.0 发布说明](https://github.com/facebook/zstd/releases/tag/v1.6.0)修复了流式解压畸形数据时暴露未初始化内存的问题（CVE-2026-124851）。最终实现与验证见 [接入验证](../dev/deepseek-harness.md)。
