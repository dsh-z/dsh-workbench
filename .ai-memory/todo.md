# 反重力指挥 DSH 规范工作台 · 待办与接续锚点

## 已完成
- [x] 基础架构：工作区根目录 + `.dsh-project` 看板锚点（首行 `反重力指挥dsh`）。
- [x] 规范文档：`docs/command-workflow.md`（角色分工、模型档位与超时、四段式契约、看板联动、并发熔断、验收归档）。
- [x] 模板：`templates/task-brief.template.md`（写任务）、`templates/scout-brief.template.md`（只读侦察）。
- [x] 脚本：`scripts/validate-brief.ps1`（任务书校验）、`scripts/dispatch-dsh.ps1`（派发封装，支持 `-DryRun`）。
- [x] 测试：`tests/verify-workflow.ps1` 五项断言全绿，末行 `[SUMMARY] 5/5 passed`。
- [x] 初始提交：`chore: 初始化反重力指挥 DSH 规范工作台与校验流程`。

## 待办（后续演进）
- [ ] 真实任务看板联动演练：用 `dispatch-dsh.ps1` 实派一次侦察任务，核对看板条目 `queued → running → done` 与退出码回执。
- [ ] 多路并发派发封装：派发前按白名单交集做路径隔离预检，有交集即拒派并提示串行。
- [ ] 失败熔断自动化：同一任务连续 2 次非 0 自动停止重试，并在看板备注退出码与日志尾部。
- [ ] `output/` 归档约定落地：按 `output/<日期>-<任务名>/` 存放回执与证据，便于回溯。
- [ ] 校验脚本扩展：白名单目录 / 通配符 / `..` 越界检测，验收命令只读性检查。
- [ ] 二线升级留痕：`provider/model/ReasoningEffort/TimeoutSec` 变更记录成表格，避免口头升级。
- [ ] 在 Antigravity 左侧 Projects 中打开本目录，开始独立对话管理。
