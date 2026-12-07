# DeepSeek Harness 接入验证 · 2026-12-07

本次实现了 DeepSeek Harness 的会话索引、本机用量和基于日志的实时状态，不需要 dsh 插件。使用方法见 [README](../../README.md#使用-deepseek-harness)，格式依据见 [调研](../research/deepseek-harness.md)，读取设计见 [架构说明](../tech/architecture.md)。

| 验证入口 | 观察结果 |
|---|---|
| `AW_SPM_NO_SANDBOX=1 bash Scripts/check.sh --native-file-events` | 52 项核心检查通过，更新签名检查通过。dsh 用例覆盖：多帧增量、撕裂尾帧等待、官方编码器生成的熵编码帧、损坏帧跳过、无法分帧的剩余部分、fork 复制只计一次、同目录取最高版本、旧格式与总量不符时标记部分统计、重启后的历史账本、状态生命周期（工具、批准、提问、各终态、cwd 变化不改项目名），以及 2 MiB 以上压缩日志的冷启动。还覆盖并行工具调用：本机真实日志中一步最多有 3 个并行调用，只有对应的回答或批准才会结束等待状态。未安装的来源不再使年度历史显示为部分统计。破坏去重键或重排队条件时，对应用例会失败。 |
| `watcherctl scan --provider dsh --days 30`（临时数据目录） | 本机 `~/.dsh` 只读索引：5 个 v4 会话，31 条记录，528,122 token，其中缓存读 410,921，输出 6,919。另有 2 个只有 v0 文件的会话计为未支持格式，结果标为部分统计。用 `zstd -dc` 加独立脚本按 `message.id` 去重计算，结果逐项一致。 |
| `AW_SPM_NO_SANDBOX=1 bash Scripts/build.sh` | Release 构建与深度签名校验通过。应用包含 `Licenses/zstd.txt` 和 `Brand/dsh.png`。 |
| `--export-showcase` | 用合成数据渲染首页（浅色与深色）、DSH 详情页和年度历史页。footer 能放下四个额度环和今日数字。详情页标题过长时，Agent 切换器移到下一行。该项只验证渲染。 |

**未验证。** 没有在运行中的 dsh 会话里观察菜单栏状态变化。实时状态只用合成日志和本机已有日志的格式验证过。本机日志中没有批准、提问和错误事件，相关映射依据上游类型定义。仍需真实使用一轮 dsh 来验收。

zstd 来源：官方 v1.6.0 发布包，SHA-256 `2ba599ae…f5e9b8` 固定在 `Scripts/vendor-zstd.sh` 中。本机没有 gpg，未校验发布签名。只编译 `lib/common` 和 `lib/decompress`，关闭汇编、legacy 和多线程。
