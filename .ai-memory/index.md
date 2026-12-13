# 反重力指挥 DSH 规范工作台 · 项目记忆索引

## [ACTIVE] 工作区约定
- 定位：**反重力指挥 DSH 规范工作台**——把「主模型拆解 → 四段式任务书 → DSH 看板执行 → 主模型验收」固化成可校验的文件、模板与脚本。
- 事实来源：以工作区文件与命令输出为准；看板只展示状态，不作为唯一依据。
- 产物归档：`output/`（按任务名或日期建目录），不散落到桌面或系统盘。
- 编码红线：所有 `.ps1` 一律 UTF-8 with BOM；`.dsh-project` 一律 UTF-8 无 BOM。

## 核心入口
| 入口 | 作用 |
| --- | --- |
| `docs/command-workflow.md` | 指挥流程规范：角色分工、模型档位与超时、四段式任务书契约、看板联动、并发隔离与熔断、验收归档 |
| `templates/task-brief.template.md` | 写任务（`workspace-write`）四段式任务书模板 |
| `templates/scout-brief.template.md` | 只读侦察（`read-only`）任务书模板 |
| `scripts/validate-brief.ps1` | 任务书校验：章节齐全、正文非空、未替换占位符提醒，按 `-Mode` 判定验收段 |
| `scripts/dispatch-dsh.ps1` | 派发封装：默认先调 `validate-brief.ps1`；`-DryRun` 只打印配置与完整命令预览，不启动看板 |
| `tests/verify-workflow.ps1` | 自动化校验：编码与解析、锚点、模板校验、反例、DryRun 五项断言 |

## 看板锚点 `.dsh-project`
- 位于工作区根目录，首行即看板项目名：`反重力指挥dsh`（长度 8，≤ 60）。
- 只读锚点：不改内容、不改编码、不加空行；派发时 `-Project` 必须与首行一致。
- 读取顺序：`-Project` 显式值 → `.dsh-project` 首行（超 60 字截断）→ 工作目录末段名。

## 校验与派发
```powershell
# 全量校验：期望末行 [SUMMARY] 5/5 passed，exit 0；任一失败 exit 1
powershell -NoProfile -ExecutionPolicy Bypass -File tests\verify-workflow.ps1

# 只看派发参数与命令预览，不拉起看板
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\dispatch-dsh.ps1 `
  -PromptFile templates\scout-brief.template.md -Title "测试预览" -DryRun
```

## Dead Ends（避坑记录）
- **PowerShell 5.1 读取含中文的 `.ps1` 必须 UTF-8 with BOM**：缺 BOM 时按 ANSI 解码中文注释与字符串，直接触发语法解析错误（`Parser::ParseFile` 报错、脚本起不来）。保存时选「UTF-8 with BOM」，或写盘后补：`[System.IO.File]::WriteAllText($p,$t,(New-Object System.Text.UTF8Encoding($true)))`。
- `.dsh-project` 反过来必须**无 BOM**，首行只放项目名；加 BOM 或加空行会让看板项目名带脏字符。
- 派发脚本内部用 `powershell.exe` 起子进程校验，退出码只认 `$LASTEXITCODE`；`$?` 只表示上一条命令是否执行成功，不能当子进程退出码。
- 中文路径工作区下不要用 `-Command` 拼字符串调子脚本，引号与控制台编码会二次破坏参数；统一 `-File` + 参数数组。
