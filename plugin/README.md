# 反重力指挥 DSH 工作台插件

把「主模型拆解 → 四段式任务书 → DSH 看板执行 → 主模型验收」打包成标准 Antigravity 插件。插件提供规则、技能、派发与验收脚本，业务项目只需保留 `.dsh-project` 锚点。

## 能力

- 生成受预算控制的骨架地图与上下文包，降低主模型读仓库成本。
- 生成 task / scout 两类四段式任务书，并做白名单、占位符、体积与只读模式校验。
- 预览或正式派发 DSH 看板任务，支持批量并发、worktree 隔离、失败熔断与通道回退。
- 两阶段交付验收、账本汇总与 Token 统计。

## 目录结构

```text
plugin/
├── plugin.json                  # 插件清单（仅官方白名单字段）
├── README.md                    # 本说明
├── rules/
│   └── AGENTS.md                # 主模型加载技能的提示规则
└── skills/
    └── dsh-workbench/
        └── SKILL.md             # 技能说明与标准工作流
```

安装后，仓库 `scripts/*.ps1` 与 `templates/*.md` 会同步到：

```text
<安装目录>/skills/dsh-workbench/scripts/
<安装目录>/skills/dsh-workbench/templates/
```

## 安装

在仓库根目录执行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\install-plugin.ps1
```

默认安装到 `$env:USERPROFILE\.gemini\config\plugins\dsh-workbench`。自定义目录或先清空旧安装：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\install-plugin.ps1 -TargetDir "D:\plugins\dsh-workbench"
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\install-plugin.ps1 -Clean
```

安装脚本会复制 `plugin/` 全部结构，同步脚本与模板，并校验 `plugin.json` 可解析、`.md` 无 BOM、`.ps1` 有 BOM 且通过 PowerShell 5.1 语法解析。任一项失败即返回非 0。
