# 反重力指挥 DSH 规范工作台

本工作区用于固化并演练「**主模型规划拆解 + DSH 上看板执行**」的标准指挥流程：
主模型只负责拆解任务、产出四段式任务书与派发指令；执行侧由 DSH 看板驱动多个执行单元，进度与结果在看板上实时可见、可审计、可复盘。

## 项目目标

- **标准化指挥链路**：把「任务拆解 → 任务书派发 → 看板执行 → 结果回收 → 校验归档」固化成可复用的流程，而不是每次临时发挥。
- **任务书四段式**：所有派发任务必须写清 `目标 / 边界 / 验收 / 回执` 四段，禁止含糊指令直接下发。
- **可审计**：每次运行的输入、输出、日志与回执均可追溯到具体任务与执行单元；默认落盘 `output/runs/` 并登记 `runs.jsonl` 账本。
- **可自动化验证**：结构、格式、锚点、白名单与 BOM 等约束由脚本校验，人工只做判断类工作。

## 目录结构

```text
反重力指挥dsh/
├── .ai-memory/                 # 项目记忆：index.md（索引）+ todo.md（待办/接续）
├── .githooks/pre-commit        # 提交前自动回归，非 0 即中止
├── .dsh-project                # 看板锚点（UTF-8 无 BOM，首行即项目名）
├── docs/command-workflow.md    # 指挥流程规范
├── templates/                  # task / scout 四段式任务书模板
├── scripts/                    # 校验、生成、派发、验收、汇总脚本（8 个入口）
├── tests/verify-workflow.ps1   # 20 项回归校验
├── input/briefs/               # 待派发任务书
└── output/                     # 运行资产（不入库）：runs / cmd-logs / reviews / repomap.md
```

## 脚本入口

| 入口 | 作用 |
| --- | --- |
| `scripts/validate-brief.ps1` | 任务书校验：章节齐全、正文非空、白名单越界、行数软上限（`-MaxLines` / `-StrictSize`）与回执要求（`-StrictReceipt`） |
| `scripts/new-brief.ps1` | 生成任务书骨架（`-Type task\|scout`），`-Goal` 注入目标、`-ContextFrom` 自动写入 `# 上下文包` |
| `scripts/build-repomap.ps1` | 生成受行数预算控制的骨架地图 `output/repomap.md`（默认 `-MaxLines 200`） |
| `scripts/dispatch-dsh.ps1` | 派发封装：默认校验后执行，完整输出落盘 `raw.log` / `receipt.md` / `brief.md`，终端只回精简回执、耗时与 Token（`-RawStream` 看全量） |
| `scripts/dispatch-batch.ps1` | 多任务书批量派发：滑动窗口并发池（`-MaxParallel`），`-UseWorktree` 可选物理隔离 |
| `scripts/run-compact-cmd.ps1` | 压缩长命令输出（通过 ≤15 行 / 失败 ≤40 行），聚焦失败上下文 |
| `scripts/verify-delivery.ps1` | 两阶段验收：白名单 / BOM / 语法 / 锚点硬校验，`-DispatchReview` 生成跨模型复核任务书 |
| `scripts/summarize-runs.ps1` | 账本汇总：阶段总览、二线升级留痕、耗时与 Token 统计、`/compact` 建议 |

## dispatch-dsh.ps1 关键参数

- **默认通道与自动回退**：默认使用 `auto/deepseek-v4.1-flash`；遇到 `exit 53 / 124 / 125` 时自动回退至备选通道（`ai-feiyuapi/deepseek-v4.1-flash` / `workbuddy/deepseek-v4.1-flash`），可通过 `-DisableFallback` 关闭自动回退。
- `-SkipValidate`：跳过同目录 `validate-brief.ps1` 的任务书校验直接派发；仅在任务书已人工确认时使用，预览中会显示 `Validate : 已跳过（-SkipValidate）`。
- `-DisableCircuitBreaker`：本次派发跳过「同一任务键连续失败」熔断门禁（不写重置记录）；需要清空历史计数用 `-ResetCircuit`。
- `-WatchScript` / 环境变量 `DSH_WATCH_SCRIPT`：看板监听脚本路径，优先级为 `-WatchScript` > `DSH_WATCH_SCRIPT` > 内置默认路径。
- **exit 2**：派发前的环境/配置类中止（路径解析失败、找不到校验脚本或看板监听脚本、归档目录解析失败等），用于与「任务书校验失败」的透传退出码区分。

## verify-delivery.ps1 关键参数

- `-ChangedFiles`：本次变更清单，阶段一据此核对白名单越界，并逐一校验 `.ps1` 的 UTF-8 BOM 与 PS 5.1 语法。
- `-RequireChanged`：变更清单为空即判失败，防止「没有任何改动也算通过」。
- `-ReviewModel`：`-DispatchReview` 生成的跨模型复核任务书所用模型（默认 `codex/gpt-6-luna`）。
- `-DispatchReview` / `-ExecuteReview`：仅生成复核任务书预览 / 真实执行复核并透传派发退出码。
- 复核派发走 `dispatch-dsh.ps1`：其默认核对本地面板锁定模型列表，模型不在列表内即拦截，改 `-ReviewModel` 时须从锁定列表中选（同级备选 `api1-feiyuapi/gpt-6.2-sol`、`workbuddy/glm-5.3-flash`）；网关不可达时降级为告警放行，离线演练可加 `-SkipModelCheck` 跳过核对。

## 与 dsh-flight-recorder 看板联动

- **项目锚点**：仓库根目录的 `.dsh-project` 文件（首行 `反重力指挥dsh`，UTF-8 无 BOM）是看板的归属识别标记。
  `dsh-flight-recorder` 读取该文件即把本工作区的运行记录挂到对应看板项目下，无需在每次运行时手工传项目名。
- **看板监听**：通过 `run-dsh-watch.ps1` 启动看板侧监听，将本工作区的运行事件（任务开始/结束、输出落盘、校验结果）推送到看板。
- **使用顺序**：
  1. 确认根目录存在 `.dsh-project` 且首行为项目名；
  2. 启动 `run-dsh-watch.ps1` 建立看板监听；
  3. 主模型按四段式任务书派发任务；
  4. 执行结果落盘至 `output/`，在看板核对状态与回执。

## 验证

```powershell
# 全量回归：期望末行 [SUMMARY] 20/20 passed，exit 0
powershell -NoProfile -ExecutionPolicy Bypass -File tests\verify-workflow.ps1
```

提交时 `.githooks/pre-commit` 自动执行同一套校验（`core.hooksPath=.githooks`）；失败即中止提交，不允许 `--no-verify` 绕过。

## 边界约定

- 不在工作区之外读写文件。
- 不拉起常驻守护进程；看板监听按需启动、用完即停。
- `.ai-memory/`、`input/`、`output/` 为运行资产，不删除、不随意重写。
- 编码红线：`.ps1` 一律 UTF-8 with BOM；`.dsh-project` 与文档一律 UTF-8 无 BOM。
