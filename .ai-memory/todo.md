# 反重力指挥 DSH 规范工作台 · 待办与接续锚点

## 已完成（基线）
- [x] 基础架构：工作区根目录 + `.dsh-project` 看板锚点（首行 `反重力指挥dsh`）。
- [x] 规范文档：`docs/command-workflow.md`（角色分工、模型档位与超时、四段式契约、看板联动、并发熔断、验收归档）。
- [x] 模板：`templates/task-brief.template.md`（写任务）、`templates/scout-brief.template.md`（只读侦察）。
- [x] 脚本：`scripts/validate-brief.ps1`（任务书校验）、`scripts/dispatch-dsh.ps1`（派发封装，支持 `-DryRun`）。
- [x] 测试：`tests/verify-workflow.ps1` 十一项断言全绿，末行 `[SUMMARY] 11/11 passed`。
- [x] 初始提交：`chore: 初始化反重力指挥 DSH 规范工作台与校验流程`。

## 优化项
- [x] 1 任务书校验增强：`validate-brief.ps1` 新增 `-AllowPlaceholders`；拦截未替换的中文 `<...>` 占位符、白名单 `*` 通配符 / `..` 回溯，以及只读模式下的写操作声明。
- [x] 2 任务书生成器：`scripts/new-brief.ps1` 按 `-Type task|scout` 生成 `<yyyyMMdd>-<Name>.md` 骨架，`-Goal` 可注入目标，重名默认拒绝、需 `-Force` 覆盖。
- [x] 3 批量派发封装：`scripts/dispatch-batch.ps1` 支持 `-PromptFiles` 多任务书，派发前做写白名单交集预检，有交集即拒派并提示串行。
- [x] 4 退出码中文诊断：`dispatch-dsh.ps1` 对 exit 53 / 124 / 125 / 127 输出中文原因，并给出可复制的升级重跑命令预览，退出码原样透传。
- [x] 5 提交钩子：`.githooks/pre-commit` 先跑 `tests/verify-workflow.ps1`，非 0 即中止提交；已通过 `git config core.hooksPath .githooks` 生效。
- [ ] 6 看板侧优化（待办）：真实任务看板联动演练——用 `dispatch-dsh.ps1` 实派一次侦察任务，核对看板条目 `queued → running → done` 与退出码回执。

## 待办（后续演进）
- [ ] 失败熔断自动化：同一任务连续 2 次非 0 自动停止重试，并在看板备注退出码与日志尾部。
- [ ] `output/` 归档约定落地：按 `output/<日期>-<任务名>/` 存放回执与证据，便于回溯。
- [ ] 二线升级留痕：`provider/model/ReasoningEffort/TimeoutSec` 变更记录成表格，避免口头升级。
- [ ] 在 Antigravity 左侧 Projects 中打开本目录，开始独立对话管理。
