---
name: dsh-workbench
description: 反重力指挥 DSH 工作台技能：把需求拆解为四段式任务书，生成骨架地图，派发 DSH 看板任务并完成两阶段交付验收。
---

# 反重力指挥 DSH 工作台

本技能把「主模型拆解 → 四段式任务书 → DSH 看板执行 → 主模型验收」固化为可校验的工作流。业务项目只需保留 `.dsh-project`，脚本、模板和规则都由插件提供。

## 脚本位置

安装后的脚本统一位于：

```text
$HOME/.gemini/config/plugins/dsh-workbench/skills/dsh-workbench/scripts/
```

Windows 下等价于 `$env:USERPROFILE\.gemini\config\plugins\dsh-workbench\skills\dsh-workbench\scripts\`。模板位于同级 `templates\`。调用时始终使用插件内的绝对路径，不要把脚本复制进业务项目；`new-brief.ps1` 会按自身位置读取模板，与当前工作目录无关。

## 标准 5 步工作流

1. **定界与骨架**：确认业务项目根目录存在 `.dsh-project`（首行项目名、UTF-8 无 BOM）；需要上下文时运行 `build-repomap.ps1` 生成受行数预算控制的骨架地图。
2. **生成任务书**：运行 `new-brief.ps1 -Type task|scout -Name <短标识> -Goal <目标>`；默认写入当前业务目录的 `input\briefs\`，需要上下文时加 `-ContextFrom`。
3. **校验任务书**：运行 `validate-brief.ps1 -PromptFile <任务书> -Mode workspace-write|read-only`，确认四段齐全、白名单精确、无越界与占位符残留。
4. **派发执行**：预览用 `dispatch-dsh.ps1 -PromptFile <任务书> -Title <标题> -DryRun`；确认看板监听就绪后去掉 `-DryRun`。多任务用 `dispatch-batch.ps1`，并发窗口 1–8，需要物理隔离时加 `-UseWorktree`。
5. **验收归档**：运行 `verify-delivery.ps1 -PromptFile <任务书> -ChangedFiles <文件>` 做白名单、编码、语法、锚点硬校验，再按需跨模型复核；用 `summarize-runs.ps1` 汇总账本与 Token。

## 内置侧边栏可视化面板

插件内置 MCP App 面板「DSH 工作台」。可通过 `open_dsh_workbench` 工具打开，也可从侧窗/边栏的「DSH 工作台」入口直接进入。面板复用本技能脚本，可查看项目账本与熔断状态、刷新骨架地图、生成四段式任务书，无需离开当前工作区。相关文件随插件同步安装：`mcp_config.json`、`mcp\server.mjs`、`mcp\app.html`；运行面板需要本机可用的 `node`。

## 模型分层

| 层级 | 模型 | 适用场景 |
| --- | --- | --- |
| 主力 | `auto/deepseek-v4.1-flash` | 默认派发、写任务、常规实现与修复 |
| 只读侦察 | `workbuddy/hy4flash-free` | 只读侦察、简单文件巡查，超时约 300 秒 |
| 二线 | `codex/gpt-6-luna` | 复杂改造、长链路排查与跨模型复核，超时约 600 秒 |

主模型连续失败或需要更强推理时，先拆小任务，再按二线模型升级重跑；模型必须存在于面板锁定列表，否则派发前直接 `exit 53`。

## exit 126 熔断解除

同一 `taskKey` 连续失败 2 次后，`dispatch-dsh.ps1` 会在派发前直接 `exit 126`，不会拉起看板任务。处理顺序：

1. 读 `runs.jsonl` 与对应 `raw.log`，确认失败原因，先拆小任务或升级模型；
2. 确认要重派后，在命令中追加 `-ResetCircuit`，脚本会写入重置记录并放行本次派发；
3. 不要手工删账本或改状态来绕过熔断。

## BOM / 无 BOM 红线

- `.ps1` 一律 **UTF-8 with BOM**；缺 BOM 时 PowerShell 5.1 会按 ANSI 解码中文并触发语法错误。
- `.md`、`.dsh-project`、`plugin.json`、生成的任务书一律 **UTF-8 无 BOM**；给 `.md` 加 BOM 会让标题和看板锚点带上脏字符。
- 新增或修改文件后先自检字节：`.ps1` 前三字节为 `EF BB BF`，`.md` / `.json` 不得以这三个字节开头，再用 `validate-brief.ps1` 与回归脚本复核。
