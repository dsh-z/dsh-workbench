# 反重力指挥 DSH 规范工作台 · 待办与接续锚点

## 已完成（基线）
- [x] 基础架构：工作区根目录 + `.dsh-project` 看板锚点（首行 `反重力指挥dsh`）。
- [x] 规范文档：`docs/command-workflow.md`（角色分工、模型档位与超时、四段式契约、看板联动、并发熔断、验收归档）。
- [x] 模板：`templates/task-brief.template.md`（写任务）、`templates/scout-brief.template.md`（只读侦察）。
- [x] 脚本：`scripts/validate-brief.ps1`、`scripts/dispatch-dsh.ps1`（支持 `-DryRun`）。
- [x] 初始提交：`chore: 初始化反重力指挥 DSH 规范工作台与校验流程`。
- [x] 提交钩子：`.githooks/pre-commit` 先跑回归，非 0 即中止；`core.hooksPath=.githooks` 已生效。

## 优化项（已闭环）
- [x] 1 任务书校验增强：白名单精确性、占位符、只读模式写声明拦截。
- [x] 2 任务书生成器：`new-brief.ps1` 生成 `input/briefs/<yyyyMMdd>-<Name>.md`。
- [x] 3 批量派发封装：`dispatch-batch.ps1` 白名单交集预检 + 并发池（`-MaxParallel`）。
- [x] 4 退出码中文诊断：53 / 124 / 125 / 127 给出原因与升级命令预览，退出码透传。
- [x] 5 提交钩子：回归不过不许提交，禁止 `--no-verify` 绕过。
- [x] 6 真实侦察演练：已用 `dispatch-dsh.ps1` 实派侦察任务，核对 `queued → running → done` 与退出码回执。
- [x] 7 失败熔断自动化：`runs.jsonl` 账本 + 连续 2 败 `exit 126`，`-ResetCircuit` 解除。
- [x] 8 `output/` 归档落地：`output/runs/<yyyyMMdd>/<HHmmss>-<slug>/` 存 `raw.log` / `receipt.md` / `brief.md`，`.gitignore` 排除运行产物。
- [x] 9 二线升级留痕：账本记录 `escalated`，`summarize-runs.ps1` 单列升级留痕。
- [x] 10 本轮 P0/P1/P2 收官：回执蒸馏、骨架地图与上下文包、两阶段验收、并发池与汇总全部落地，回归 `17/17 passed`。
- [x] 11 复检优化清单清零：P1（`reason.kind`/只读否定防绕过/git stderr 容错/批量 UTF-8 解码/`DSH_WATCH_SCRIPT`）与 P2（章节顺序唯一性/`input/` 排除/熔断参数透传/实读回验/Case 18 回归）全部落地，跨模型复核放行，回归 `18/18 passed`。
- [x] 12 前后端元数据联调：`dispatch-dsh.ps1` 向 `run-dsh-watch.ps1` 透传 `-Escalated` 与 `-TaskKey`，同步更新测试桩与 Case 5 DryRun 断言，回归 `18/18 passed`。
- [x] 13 面板锁定模型对齐：`dispatch-dsh.ps1` 新增派发前 `127.0.0.1:3425/v1/models` 面板锁定校验（不在列表直接 `exit 53`），二线默认模型统一为 `codex/gpt-6-luna`，新增 Case 19，回归 `19/19 passed`。
- [x] 14 默认通道优化与自动回退：`dispatch-dsh.ps1` 与 `dispatch-batch.ps1` 默认切换为 `auto/deepseek-v4.1-flash`，新增 53/124/125 自动回退至 `ai-feiyuapi/deepseek-v4.1-flash`/`auto/glm-5.3-flash`，文档分流 `workbuddy/hy4flash-free`，新增 Case 20，回归 `20/20 passed`。
- [x] 15 插件化打包落地：修复跨项目路径引用，构建标准 Antigravity 插件源码（`plugin/`）与 `scripts/install-plugin.ps1`，安装至用户插件目录 `dsh-workbench`，新增 Case 21，回归 `21/21 passed`。
- [x] 16 侧边栏 MCP App 面板：新增 `plugin/mcp_config.json`、`plugin/mcp/server.mjs`（零依赖 stdio JSON-RPC 2.0）与 `plugin/mcp/app.html`（278 行自包含单页 UI），支持账本汇总、熔断一键解除、骨架地图刷新与任务书生成，纳入安装器与 Case 21 回归（`21/21 passed`）。

## 待办（后续演进）
- [ ] 在 Antigravity 左侧 Projects 中打开本目录，开始独立对话管理。

## 接续锚点
- 最近提交：`feat: 为 dsh-workbench 插件新增 MCP App 侧边栏控制面板（21/21 全绿）`。
- 重开对话先跑：`tests\verify-workflow.ps1`，末行应为 `[SUMMARY] 21/21 passed`。
- 下一步候选：把看板实派结果补进 `output/runs/` 归档并在 README 增加真实演练记录；任何回归失败先修脚本再看板。
