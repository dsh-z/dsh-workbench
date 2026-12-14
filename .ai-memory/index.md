# 反重力指挥 DSH 规范工作台 · 项目记忆索引

## [ACTIVE] 工作区约定
- 定位：**反重力指挥 DSH 规范工作台**——把「主模型拆解 → 四段式任务书 → DSH 看板执行 → 主模型验收」固化成可校验的文件、模板与脚本。
- 事实来源：以工作区文件与命令输出为准；看板只展示状态，不作为唯一依据。
- 产物归档：`output/runs/<yyyyMMdd>/<HHmmss>-<slug>/`（`raw.log` / `receipt.md` / `brief.md`），账本为同级 `runs.jsonl`；`output/` 不入库。
- 编码红线：所有 `.ps1` 一律 UTF-8 with BOM；`.dsh-project` 与全部 `.md` 一律 UTF-8 无 BOM。
- 模型范围：仅调用前端面板锁定列表内的模型（`127.0.0.1:3425/v1/models`）；主力 `auto/deepseek-v4.1-flash`（备选 `ai-feiyuapi/deepseek-v4.1-flash` / `workbuddy/deepseek-v4.1-flash`，支持 53/124/125 自动回退），只读侦察/简单文件分流 `workbuddy/hy4flash-free`（`off`/300s），二线 `codex/gpt-6-luna` / `api1-feiyuapi/gpt-6.2-sol` / `workbuddy/glm-5.3-flash`（`low`/600s）。

## 核心入口
| 入口 | 作用 |
| --- | --- |
| `scripts/validate-brief.ps1` | 任务书校验：章节齐全、正文非空、白名单越界、`-MaxLines`/`-StrictSize` 体积门禁、`-StrictReceipt` 回执门禁 |
| `scripts/new-brief.ps1` | 生成骨架（`-Type task\|scout`），`-Goal` 注入目标，`-ContextFrom` 注入 `# 上下文包`（前 60 行） |
| `scripts/build-repomap.ps1` | 生成受预算控制的 `output/repomap.md`（默认 `-MaxLines 200`） |
| `scripts/dispatch-dsh.ps1` | 派发封装：默认先校验；完整输出落盘、终端只回精简回执/耗时/Token；`-DryRun`、`-RawStream` |
| `scripts/dispatch-batch.ps1` | 批量派发：滑动窗口并发池（`-MaxParallel` 1–8），`-UseWorktree` 物理隔离，写白名单交集预检 |
| `scripts/run-compact-cmd.ps1` | 压缩长命令输出：通过 ≤15 行 / 失败 ≤40 行，聚焦失败上下文 |
| `scripts/verify-delivery.ps1` | 两阶段验收：白名单/BOM/语法/锚点硬校验 + `-DispatchReview` 跨模型复核 |
| `scripts/summarize-runs.ps1` | 账本汇总：阶段总览、二线升级留痕、Token 统计、`/compact` 建议 |
| `scripts/install-plugin.ps1` | 将 `plugin/` 与最新脚本/模板一键同步安装到 `~/.gemini/config/plugins/dsh-workbench` |
| `tests/verify-workflow.ps1` | 21 项回归校验（编码、BOM/LF、锚点、模板、反例、门禁、DryRun、批量、worktree、面板校验、回退、插件安装与跨项目调用） |

## 看板锚点 `.dsh-project`
- 位于工作区根目录，首行即看板项目名：`反重力指挥dsh`（长度 8，≤ 60）。
- 只读锚点：不改内容、不改编码、不加空行；派发时 `-Project` 必须与首行一致。
- 读取顺序：`-Project` 显式值 → `.dsh-project` 首行（超 60 字截断）→ 工作目录末段名。

## 校验与派发
```powershell
# 全量回归：期望末行 [SUMMARY] 21/21 passed，exit 0；任一失败 exit 1
powershell -NoProfile -ExecutionPolicy Bypass -File tests\verify-workflow.ps1

# 生成骨架地图与任务书，再预览派发参数（不拉起看板）
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\build-repomap.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\new-brief.ps1 -Type scout -Name 侦察样例 -ContextFrom README.md
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\dispatch-dsh.ps1 `
  -PromptFile input\briefs\<yyyyMMdd>-侦察样例.md -Title "测试预览" -DryRun

# 两阶段验收与账本汇总
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\verify-delivery.ps1 -PromptFile <任务书> -ChangedFiles <文件>
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\summarize-runs.ps1
```

## Dead Ends（避坑记录）
- **PowerShell 5.1 读取含中文的 `.ps1` 必须 UTF-8 with BOM**：缺 BOM 时按 ANSI 解码中文注释与字符串，直接触发语法解析错误（`Parser::ParseFile` 报错、脚本起不来）。保存时选「UTF-8 with BOM」，或写盘后补：`[System.IO.File]::WriteAllText($p,$t,(New-Object System.Text.UTF8Encoding($true)))`。
- `.dsh-project` 反过来必须**无 BOM**，首行只放项目名；加 BOM 或加空行会让看板项目名带脏字符。
- 派发脚本内部用 `powershell.exe` 起子进程校验，退出码只认 `$LASTEXITCODE`；`$?` 只表示上一条命令是否执行成功，不能当子进程退出码。
- 中文路径工作区下不要用 `-Command` 拼字符串调子脚本，引号与控制台编码会二次破坏参数；统一 `-File` + 参数数组。
- **默认回执蒸馏**：`dispatch-dsh.ps1` 不再把完整流式输出打到终端，完整内容在 `raw.log`；排查要在 `receipt.md` 之后读 `raw.log`，需要实时全量时加 `-RawStream`。
- **两败自动熔断**：同一 `taskKey` 连续失败 2 次，派发前直接 `exit 126`（不发起看板任务）；先拆小/升级模型，确认后加 `-ResetCircuit` 写重置记录再重派。
- **测试隔离**：回归与演练必须使用 `$env:TEMP` 或传临时目录 `-OutputRoot`（如 `output/runs-test`），否则会向真实 `runs.jsonl` 追加失败记录，触发假熔断。
