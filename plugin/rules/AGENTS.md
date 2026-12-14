# DSH 工作台规则

- 需要拆解或派发 DSH 任务、生成骨架地图、交付验收时，先加载 `dsh-workbench` 技能。
- 技能脚本统一从 `$HOME/.gemini/config/plugins/dsh-workbench/skills/dsh-workbench/scripts/` 调用，不要复制进业务项目。
- 业务项目只需保留 `.dsh-project`（首行项目名，UTF-8 无 BOM），任务书与产物写入业务项目自身目录。
- 任务书四段必须齐全，派发前先跑 `validate-brief.ps1`，交付按 `verify-delivery.ps1` 两阶段验收。
- 编码红线：`.ps1` 必须 UTF-8 with BOM；`.md`、`.dsh-project`、`plugin.json` 必须 UTF-8 无 BOM。
