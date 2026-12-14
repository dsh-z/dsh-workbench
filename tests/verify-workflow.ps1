# verify-workflow.ps1
# 反重力指挥 DSH 规范工作台 · 自动化校验（Windows PowerShell 5.1 兼容）
# 本文件必须保存为 UTF-8 with BOM，否则 PS 5.1 会把中文注释解析成乱码并报语法错误。
#
# 覆盖 21 项断言：
#   Case 1  scripts/*.ps1 与 tests/*.ps1 均为 UTF-8 BOM 且可被 PS 5.1 解析器解析；
#           templates/*.md、docs/*.md、README.md、.dsh-project 为 UTF-8 无 BOM；
#           .githooks/pre-commit 为 LF 换行且无 BOM
#   Case 2  .dsh-project 存在、首行非空且长度 <= 60
#   Case 3  validate-brief.ps1 对两份模板（workspace-write / read-only）传入 -AllowPlaceholders 后均返回 0
#   Case 4  缺少「# 禁止触碰边界」的临时任务书必须返回非 0
#   Case 5  dispatch-dsh.ps1 -DryRun 返回 0 且输出含项目锚点「反重力指挥dsh」
#   Case 6  未替换的中文占位符（未传 -AllowPlaceholders）必须返回非 0，传开关后返回 0
#   Case 7  -Mode read-only 且白名单声明写操作时必须返回非 0
#   Case 8  白名单列表项含 * 通配符或 .. 路径回溯时必须返回非 0
#   Case 9  new-brief.ps1 在临时目录生成 scout 任务书、-Goal 生效、重名未加 -Force 时返回非 0
#   Case 10 dispatch-batch.ps1 写隔离预检（无冲突 DryRun 放行 / 冲突 DryRun 拦截）
#   Case 11 dispatch-dsh.ps1 非零退出码中文诊断（桩 exit 53 网关提示 / 桩 exit 125 熔断与升级重跑预览）
#   Case 12 dispatch-dsh.ps1 回执蒸馏与日志落盘（final 回执 / Token 统计 / 噪音剔除 / 归档三件套）
#   Case 13 build-repomap.ps1 骨架地图生成与预算上限（-MaxLines 截断）
#   Case 14 validate-brief.ps1 体积软告警 / 严格门禁与 new-brief.ps1 -ContextFrom 注入
#   Case 15 dispatch-dsh.ps1 派发账本与两败自动熔断（exit 126 / -ResetCircuit 放行）
#   Case 16 verify-delivery.ps1 两阶段交付验收与 run-compact-cmd.ps1 命令降噪封装
#   Case 17 dispatch-batch.ps1 批量 -UseWorktree -DryRun 预览与 summarize-runs.ps1 账本汇总
#   Case 18 新增门禁回归：只读写操作拦截 / 合法 a..b.md 放行 / 章节倒序拦截 / 空 -WorkDir 兜底
#   Case 19 派发前网关面板锁定模型校验（本地 HttpListener 模拟 /v1/models，未锁定模型 exit 53 / 已锁定放行 / 网关不可达降级）
#   Case 20 通道自动回退（主模型 exit 124 后自动切换备选模型并成功，账本记录实际模型与回退标记）
#   Case 21 插件打包安装与外部跨项目调用（install-plugin 产物 / 编码 / -Clean / new-brief 模板读取）
#
# 用法：
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\verify-workflow.ps1
# 全部通过 exit 0；任一失败 exit 1。

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$script:CaseTotal = 21
$script:CasePassed = 0
$script:CaseFailed = 0

$repoRoot = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($repoRoot)) {
    $repoRoot = (Get-Location).Path
}

# ---------------------------------------------------------------- 通用工具

function Write-Detail {
    param([string]$Message)
    Write-Output ('    ' + $Message)
}

function Write-CaseHeader {
    param([int]$Index, [string]$Title)
    Write-Output ''
    Write-Output ('[CASE ' + $Index + '] ' + $Title)
}

function Write-CaseVerdict {
    param(
        [int]$Index,
        [string]$Title,
        [bool]$Ok
    )

    if ($Ok) {
        $script:CasePassed = $script:CasePassed + 1
        Write-Output ('[PASS] Case ' + $Index + ': ' + $Title)
    } else {
        $script:CaseFailed = $script:CaseFailed + 1
        Write-Output ('[FAIL] Case ' + $Index + ': ' + $Title)
    }
}

function Get-RelativePath {
    param([string]$FullPath)

    $root = $repoRoot
    if (-not $root.EndsWith([string][System.IO.Path]::DirectorySeparatorChar)) {
        $root = $root + [System.IO.Path]::DirectorySeparatorChar
    }

    if ($FullPath.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $FullPath.Substring($root.Length)
    }

    return $FullPath
}

# 调用子 PowerShell 进程，捕获退出码与合并输出（stdout + stderr）。
function Invoke-PowerShellChild {
    param([string[]]$ArgumentList)

    $output = ''
    $exitCode = -1

    try {
        $output = (& powershell.exe @ArgumentList 2>&1 | Out-String)
        $code = $LASTEXITCODE
        if ($null -eq $code) {
            $code = 0
        }
        $exitCode = [int]$code
    } catch {
        $output = $output + "`n[ERROR] " + $_.Exception.Message
        $exitCode = -1
    }

    return [pscustomobject]@{
        ExitCode = $exitCode
        Output   = $output
    }
}

# 控制台编码不一致时（子进程按 UTF-8 写出、父进程按 ANSI 解码）做一次可逆还原再比对。
function Test-TextContains {
    param(
        [string]$Text,
        [string]$Expected
    )

    if ([string]::IsNullOrEmpty($Text) -or [string]::IsNullOrEmpty($Expected)) {
        return $false
    }

    if ($Text.IndexOf($Expected, [System.StringComparison]::Ordinal) -ge 0) {
        return $true
    }

    try {
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        $bytes = [System.Text.Encoding]::Default.GetBytes($Text)
        $restored = $utf8.GetString($bytes)
        if ($restored.IndexOf($Expected, [System.StringComparison]::Ordinal) -ge 0) {
            return $true
        }
    } catch {
        # 还原失败按不包含处理。
    }

    return $false
}

# 判定文件是否为「UTF-8 无 BOM」且可被严格解码；返回 Ok / Reason。
function Test-Utf8NoBomFile {
    param([string]$Path)

    $ok = $false
    $reason = ''

    try {
        $bytes = [System.IO.File]::ReadAllBytes($Path)
        if (($bytes.Length -ge 3) -and ($bytes[0] -eq 0xEF) -and ($bytes[1] -eq 0xBB) -and ($bytes[2] -eq 0xBF)) {
            $reason = '存在 UTF-8 BOM'
        } else {
            $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
            $null = $strictUtf8.GetString($bytes)
            $ok = $true
        }
    } catch {
        $reason = '不是合法的 UTF-8 文本: ' + $_.Exception.Message
    }

    return [pscustomobject]@{
        Ok     = $ok
        Reason = $reason
    }
}

# 子进程输出是否包含未捕获异常痕迹（PS 5.1 错误记录与崩溃栈特征）。
function Test-HasUnhandledException {
    param([string]$Text)

    foreach ($marker in @('At line:', 'CategoryInfo', 'FullyQualifiedErrorId', '未处理的异常', 'Unhandled Exception')) {
        if (Test-TextContains -Text $Text -Expected $marker) {
            return $true
        }
    }

    return $false
}

# 写入临时任务书（UTF-8 BOM），返回绝对路径。
function New-TempBriefFile {
    param(
        [string]$Content,
        [string]$Prefix
    )

    $path = Join-Path $env:TEMP ($Prefix + '-' + [guid]::NewGuid().ToString('N') + '.md')
    $utf8Bom = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllText($path, $Content, $utf8Bom)

    return $path
}

# 清理临时文件；失败不阻断断言。
function Remove-TempBriefFile {
    param([string]$Path)

    if ([System.IO.File]::Exists($Path)) {
        try {
            [System.IO.File]::Delete($Path)
        } catch {
            # 忽略清理异常。
        }
    }
}

# 调用 validate-brief.ps1 的轻量包装。
function Invoke-ValidatorChild {
    param(
        [string]$PromptPath,
        [string]$Mode,
        [switch]$AllowPlaceholders
    )

    $validatorPath = Join-Path $repoRoot 'scripts\validate-brief.ps1'
    $childArgs = @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-File', $validatorPath,
        '-PromptFile', $PromptPath,
        '-Mode', $Mode
    )

    if ($AllowPlaceholders) {
        $childArgs = $childArgs + '-AllowPlaceholders'
    }

    return Invoke-PowerShellChild -ArgumentList $childArgs
}

# ---------------------------------------------------------------- Case 1

function Test-Case1 {
    Write-CaseHeader -Index 1 -Title '脚本 / 文档编码（BOM、LF）与 PS 5.1 语法解析'

    $files = New-Object 'System.Collections.Generic.List[System.IO.FileInfo]'
    foreach ($dirName in @('scripts', 'tests')) {
        $dirPath = Join-Path $repoRoot $dirName
        if ([System.IO.Directory]::Exists($dirPath)) {
            $found = @(Get-ChildItem -Path $dirPath -Filter '*.ps1' -File | Sort-Object FullName)
            foreach ($item in $found) {
                $files.Add($item)
            }
        } else {
            Write-Detail ('[WARN] 目录不存在，跳过: ' + $dirName)
        }
    }

    if ($files.Count -eq 0) {
        Write-Detail '[FAIL] 未找到任何待检查的 .ps1 文件'
        Write-CaseVerdict -Index 1 -Title '脚本 / 文档编码（BOM、LF）与 PS 5.1 语法解析' -Ok $false
        return
    }

    $allOk = $true

    foreach ($file in $files) {
        $relPath = Get-RelativePath -FullPath $file.FullName

        # 1) BOM：EF BB BF
        $bomOk = $false
        try {
            $bytes = [System.IO.File]::ReadAllBytes($file.FullName)
            if ($bytes.Length -ge 3) {
                $bomOk = (($bytes[0] -eq 0xEF) -and ($bytes[1] -eq 0xBB) -and ($bytes[2] -eq 0xBF))
            }
        } catch {
            Write-Detail ('[FAIL] ' + $relPath + ' 读取失败: ' + $_.Exception.Message)
            $allOk = $false
        }

        # 2) 语法：PowerShell 解析器
        $parseOk = $false
        $parseErrorText = ''
        try {
            $tokens = $null
            $parseErrors = $null
            $null = [System.Management.Automation.Language.Parser]::ParseFile(
                $file.FullName,
                [ref]$tokens,
                [ref]$parseErrors
            )

            if ($null -eq $parseErrors) {
                $parseOk = $true
            } elseif (@($parseErrors).Count -eq 0) {
                $parseOk = $true
            } else {
                $messages = @($parseErrors | ForEach-Object { $_.Message })
                $parseErrorText = ($messages -join ' | ')
            }
        } catch {
            $parseErrorText = $_.Exception.Message
        }

        if ($bomOk -and $parseOk) {
            Write-Detail ('[PASS] ' + $relPath + ' (BOM=OK, Parse=OK)')
        } else {
            $allOk = $false
            if (-not $bomOk) {
                Write-Detail ('[FAIL] ' + $relPath + ' 缺少 UTF-8 BOM (EF BB BF)')
            }
            if (-not $parseOk) {
                Write-Detail ('[FAIL] ' + $relPath + ' 解析报错: ' + $parseErrorText)
            }
        }
    }

    # 3) 文档与锚点：templates/*.md、docs/*.md、README.md、.dsh-project 必须 UTF-8 无 BOM。
    $docFiles = New-Object 'System.Collections.Generic.List[System.IO.FileInfo]'

    foreach ($docDir in @('templates', 'docs')) {
        $docDirPath = Join-Path $repoRoot $docDir
        if (-not [System.IO.Directory]::Exists($docDirPath)) {
            $allOk = $false
            Write-Detail ('[FAIL] 文档目录不存在: ' + $docDir)
            continue
        }

        $mdFiles = @(Get-ChildItem -Path $docDirPath -Filter '*.md' -File | Sort-Object FullName)
        if ($mdFiles.Count -eq 0) {
            $allOk = $false
            Write-Detail ('[FAIL] 目录下未找到 .md 文件: ' + $docDir)
            continue
        }

        foreach ($md in $mdFiles) {
            $docFiles.Add($md)
        }
    }

    foreach ($rootDoc in @('README.md', '.dsh-project')) {
        $rootDocPath = Join-Path $repoRoot $rootDoc
        if ([System.IO.File]::Exists($rootDocPath)) {
            $docFiles.Add((Get-Item -LiteralPath $rootDocPath -Force))
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 文件不存在: ' + $rootDoc)
        }
    }

    foreach ($doc in $docFiles) {
        $docRelPath = Get-RelativePath -FullPath $doc.FullName
        $docCheck = Test-Utf8NoBomFile -Path $doc.FullName
        if ($docCheck.Ok) {
            Write-Detail ('[PASS] ' + $docRelPath + ' (UTF-8 无 BOM)')
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] ' + $docRelPath + ' ' + $docCheck.Reason + '（文档必须 UTF-8 无 BOM）')
        }
    }

    # 4) .githooks/pre-commit：LF 换行（不得含 CRLF）且无 BOM。
    $hookPath = Join-Path $repoRoot '.githooks\pre-commit'
    $hookRelPath = '.githooks/pre-commit'

    if (-not [System.IO.File]::Exists($hookPath)) {
        $allOk = $false
        Write-Detail ('[FAIL] ' + $hookRelPath + ' 不存在')
    } else {
        $hookOk = $true
        try {
            $hookBytes = [System.IO.File]::ReadAllBytes($hookPath)

            if (($hookBytes.Length -ge 3) -and ($hookBytes[0] -eq 0xEF) -and ($hookBytes[1] -eq 0xBB) -and ($hookBytes[2] -eq 0xBF)) {
                $hookOk = $false
                Write-Detail ('[FAIL] ' + $hookRelPath + ' 存在 UTF-8 BOM（钩子必须无 BOM）')
            }

            $crCount = 0
            for ($i = 0; $i -lt $hookBytes.Length; $i++) {
                if ($hookBytes[$i] -eq 0x0D) {
                    $crCount = $crCount + 1
                }
            }

            if ($crCount -gt 0) {
                $hookOk = $false
                Write-Detail ('[FAIL] ' + $hookRelPath + ' 含 ' + $crCount + ' 个 CR 字节（必须 LF 换行，不得 CRLF）')
            } elseif ($hookOk) {
                $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
                $null = $strictUtf8.GetString($hookBytes)
            }

            if ($hookOk) {
                Write-Detail ('[PASS] ' + $hookRelPath + ' (LF, 无 BOM)')
            }
        } catch {
            $hookOk = $false
            Write-Detail ('[FAIL] ' + $hookRelPath + ' 检查失败: ' + $_.Exception.Message)
        }

        if (-not $hookOk) {
            $allOk = $false
        }
    }

    Write-Detail ('共检查 ' + $files.Count + ' 个 .ps1 文件与 ' + $docFiles.Count + ' 个文档文件')
    Write-CaseVerdict -Index 1 -Title '脚本 / 文档编码（BOM、LF）与 PS 5.1 语法解析' -Ok $allOk
}

# ---------------------------------------------------------------- Case 2

function Test-Case2 {
    Write-CaseHeader -Index 2 -Title '.dsh-project 看板锚点（存在 / 首行非空 / 长度 <= 60）'

    $anchorPath = Join-Path $repoRoot '.dsh-project'
    $ok = $false
    $firstLine = ''

    if (-not [System.IO.File]::Exists($anchorPath)) {
        Write-Detail ('[FAIL] 锚点文件不存在: ' + $anchorPath)
        Write-CaseVerdict -Index 2 -Title '.dsh-project 看板锚点（存在 / 首行非空 / 长度 <= 60）' -Ok $false
        return
    }

    Write-Detail ('[PASS] 锚点文件存在: ' + $anchorPath)

    try {
        $raw = [System.IO.File]::ReadAllText($anchorPath, [System.Text.Encoding]::UTF8)
        $raw = $raw.TrimStart([char]0xFEFF)
        $lines = @($raw -split '\r\n|\n|\r')
        if ($lines.Count -gt 0) {
            $firstLine = $lines[0].Trim()
        }
    } catch {
        Write-Detail ('[FAIL] 锚点读取失败: ' + $_.Exception.Message)
        Write-CaseVerdict -Index 2 -Title '.dsh-project 看板锚点（存在 / 首行非空 / 长度 <= 60）' -Ok $false
        return
    }

    if ([string]::IsNullOrWhiteSpace($firstLine)) {
        Write-Detail '[FAIL] 锚点首行为空'
    } elseif ($firstLine.Length -gt 60) {
        Write-Detail ('[FAIL] 锚点首行超长: ' + $firstLine.Length + ' > 60')
    } else {
        Write-Detail ('[PASS] 首行: ' + $firstLine + '（长度 ' + $firstLine.Length + '）')
        $ok = $true
    }

    Write-CaseVerdict -Index 2 -Title '.dsh-project 看板锚点（存在 / 首行非空 / 长度 <= 60）' -Ok $ok
}

# ---------------------------------------------------------------- Case 3

function Test-Case3 {
    Write-CaseHeader -Index 3 -Title 'validate-brief.ps1 对两份模板均返回 0'

    $validatorPath = Join-Path $repoRoot 'scripts\validate-brief.ps1'
    if (-not [System.IO.File]::Exists($validatorPath)) {
        Write-Detail ('[FAIL] 校验脚本不存在: ' + $validatorPath)
        Write-CaseVerdict -Index 3 -Title 'validate-brief.ps1 对两份模板均返回 0' -Ok $false
        return
    }

    $targets = @(
        [pscustomobject]@{
            File    = 'templates\task-brief.template.md'
            Mode    = 'workspace-write'
        },
        [pscustomobject]@{
            File    = 'templates\scout-brief.template.md'
            Mode    = 'read-only'
        }
    )

    $allOk = $true

    foreach ($target in $targets) {
        $promptPath = Join-Path $repoRoot $target.File
        if (-not [System.IO.File]::Exists($promptPath)) {
            Write-Detail ('[FAIL] 模板不存在: ' + $target.File)
            $allOk = $false
            continue
        }

        $childArgs = @(
            '-NoProfile',
            '-ExecutionPolicy', 'Bypass',
            '-File', $validatorPath,
            '-PromptFile', $promptPath,
            '-Mode', $target.Mode,
            '-AllowPlaceholders'
        )

        $result = Invoke-PowerShellChild -ArgumentList $childArgs

        if ($result.ExitCode -eq 0) {
            Write-Detail ('[PASS] ' + $target.File + '（Mode=' + $target.Mode + '）exit 0')
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] ' + $target.File + '（Mode=' + $target.Mode + '）exit ' + $result.ExitCode)
            foreach ($line in @(($result.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('       ' + $line.Trim())
            }
        }
    }

    Write-CaseVerdict -Index 3 -Title 'validate-brief.ps1 对两份模板均返回 0' -Ok $allOk
}

# ---------------------------------------------------------------- Case 4

function Test-Case4 {
    Write-CaseHeader -Index 4 -Title '缺少「# 禁止触碰边界」的任务书必须返回非 0'

    $validatorPath = Join-Path $repoRoot 'scripts\validate-brief.ps1'
    if (-not [System.IO.File]::Exists($validatorPath)) {
        Write-Detail ('[FAIL] 校验脚本不存在: ' + $validatorPath)
        Write-CaseVerdict -Index 4 -Title '缺少「# 禁止触碰边界」的任务书必须返回非 0' -Ok $false
        return
    }

    $tempFile = Join-Path $env:TEMP ('dsh-brief-missing-boundary-' + [guid]::NewGuid().ToString('N') + '.md')

    $content = @'
# 任务目标

验证任务书缺少边界章节时校验脚本必须失败。

# 允许改动文件白名单

- `tests/verify-workflow.ps1`

# 指定验收命令

在 `d:\Workspaces\反重力指挥dsh` 执行：

```powershell
Get-ChildItem tests -File
```
'@

    $ok = $false

    try {
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        [System.IO.File]::WriteAllText($tempFile, $content, $utf8Bom)
        Write-Detail ('[INFO] 临时任务书: ' + $tempFile)

        $childArgs = @(
            '-NoProfile',
            '-ExecutionPolicy', 'Bypass',
            '-File', $validatorPath,
            '-PromptFile', $tempFile,
            '-Mode', 'workspace-write'
        )

        $result = Invoke-PowerShellChild -ArgumentList $childArgs

        if ($result.ExitCode -ne 0) {
            $ok = $true
            Write-Detail ('[PASS] 预期失败已触发，exit ' + $result.ExitCode)
            $failLines = @(($result.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })
            foreach ($line in $failLines) {
                Write-Detail ('       ' + $line.Trim())
            }
        } else {
            Write-Detail '[FAIL] 缺少边界章节却返回 exit 0（校验逻辑存在漏判）'
        }
    } catch {
        Write-Detail ('[FAIL] 用例执行异常: ' + $_.Exception.Message)
        $ok = $false
    } finally {
        if ([System.IO.File]::Exists($tempFile)) {
            try {
                [System.IO.File]::Delete($tempFile)
                Write-Detail ('[INFO] 临时文件已清理: ' + [System.IO.Path]::GetFileName($tempFile))
            } catch {
                Write-Detail ('[WARN] 临时文件清理失败: ' + $_.Exception.Message)
            }
        }
    }

    Write-CaseVerdict -Index 4 -Title '缺少「# 禁止触碰边界」的任务书必须返回非 0' -Ok $ok
}

# ---------------------------------------------------------------- Case 5

function Test-Case5 {
    Write-CaseHeader -Index 5 -Title 'dispatch-dsh.ps1 -DryRun 返回 0 且预览含项目锚点'

    $dispatchPath = Join-Path $repoRoot 'scripts\dispatch-dsh.ps1'
    if (-not [System.IO.File]::Exists($dispatchPath)) {
        Write-Detail ('[FAIL] 派发脚本不存在: ' + $dispatchPath)
        Write-CaseVerdict -Index 5 -Title 'dispatch-dsh.ps1 -DryRun 返回 0 且预览含项目锚点' -Ok $false
        return
    }

    # DryRun 用例使用一份可通过校验的任务书，避免模板占位符影响派发集成断言。
    $briefContent = @'
# 任务目标

验证 dispatch-dsh.ps1 -DryRun 能解析配置并打印预览。

# 允许改动文件白名单

无改动（只读侦察）。

# 禁止触碰边界

- 严禁修改 `README.md` 与 `docs/`。
- 严禁创建、删除或重命名任何文件。

# 指定验收命令

Get-ChildItem tests -File
'@

    $tempBrief = New-TempBriefFile -Content $briefContent -Prefix 'dsh-brief-dispatch'

    # 默认主力模型（flash + off）：预览必须带 -TaskKey，但不得带 -Escalated。
    $childArgs = @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-File', $dispatchPath,
        '-PromptFile', $tempBrief,
        '-Title', '测试预览',
        '-DryRun'
    )

    # 二线模型（pro + low + 显式任务键）：预览必须同时带 -Escalated 与 -TaskKey。
    $escalatedArgs = @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-File', $dispatchPath,
        '-PromptFile', $tempBrief,
        '-Title', '测试预览二线',
        '-Model', 'codex/gpt-6-luna',
        '-ReasoningEffort', 'low',
        '-TaskKey', 'smoke-key',
        '-DryRun'
    )

    $result = $null
    $escalatedResult = $null
    try {
        $result = Invoke-PowerShellChild -ArgumentList $childArgs
        $escalatedResult = Invoke-PowerShellChild -ArgumentList $escalatedArgs
    } finally {
        Remove-TempBriefFile -Path $tempBrief
    }
    $ok = $false

    if ($result.ExitCode -ne 0) {
        Write-Detail ('[FAIL] -DryRun 返回 exit ' + $result.ExitCode + '（预期 0）')
    } else {
        Write-Detail '[PASS] -DryRun 返回 exit 0'
    }

    $expected = '反重力指挥dsh'
    $hasAnchor = Test-TextContains -Text $result.Output -Expected $expected

    if ($hasAnchor) {
        Write-Detail ('[PASS] 输出包含项目锚点: ' + $expected)
    } else {
        Write-Detail ('[FAIL] 输出未包含项目锚点: ' + $expected)
    }

    # DryRun 透传断言 1：默认主力模型预览含 -TaskKey 且不含 -Escalated。
    $defaultHasTaskKey = Test-TextContains -Text $result.Output -Expected '-TaskKey '
    $defaultHasEscalated = Test-TextContains -Text $result.Output -Expected '-Escalated'

    if ($defaultHasTaskKey -and (-not $defaultHasEscalated)) {
        Write-Detail '[PASS] 默认主力模型 -DryRun 预览含 -TaskKey 且不含 -Escalated'
    } else {
        Write-Detail ('[FAIL] 默认主力模型 -DryRun 预览透传异常（含 -TaskKey=' + $defaultHasTaskKey + '，含 -Escalated=' + $defaultHasEscalated + '）')
    }

    # DryRun 透传断言 2：二线模型预览同时含 -Escalated 与 -TaskKey smoke-key。
    $escalatedHasFlag = Test-TextContains -Text $escalatedResult.Output -Expected '-Escalated'
    $escalatedHasTaskKey = Test-TextContains -Text $escalatedResult.Output -Expected '-TaskKey smoke-key'

    if (($escalatedResult.ExitCode -eq 0) -and $escalatedHasFlag -and $escalatedHasTaskKey) {
        Write-Detail '[PASS] 二线模型 -DryRun 预览同时含 -Escalated 与 -TaskKey smoke-key'
    } else {
        Write-Detail ('[FAIL] 二线模型 -DryRun 预览透传异常（exit=' + $escalatedResult.ExitCode + '，含 -Escalated=' + $escalatedHasFlag + '，含 -TaskKey smoke-key=' + $escalatedHasTaskKey + '）')
    }

    if (($result.ExitCode -eq 0) -and $hasAnchor -and $defaultHasTaskKey -and (-not $defaultHasEscalated) -and
        ($escalatedResult.ExitCode -eq 0) -and $escalatedHasFlag -and $escalatedHasTaskKey) {
        $ok = $true
    }

    $previewLines = @(($result.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })
    foreach ($line in $previewLines) {
        Write-Detail ('       ' + $line.TrimEnd())
    }

    Write-CaseVerdict -Index 5 -Title 'dispatch-dsh.ps1 -DryRun 返回 0 且预览含项目锚点' -Ok $ok
}

# ---------------------------------------------------------------- Case 6

function Test-Case6 {
    $title = '未替换的中文占位符必须返回非 0（-AllowPlaceholders 时跳过）'
    Write-CaseHeader -Index 6 -Title $title

    $briefContent = @'
# 任务目标

验证未替换的中文占位符会被拦截。

需把产物写入 <目标目录>，并在完成后回执。

# 允许改动文件白名单

- `tests/verify-workflow.ps1`

# 禁止触碰边界

- 严禁修改 `README.md`、`docs/` 与 `templates/`。

# 指定验收命令

在 `d:\Workspaces\反重力指挥dsh` 执行：

```powershell
Get-ChildItem tests -File
```
'@

    $tempBrief = New-TempBriefFile -Content $briefContent -Prefix 'dsh-brief-placeholder'
    $ok = $false

    try {
        $blocked = Invoke-ValidatorChild -PromptPath $tempBrief -Mode 'workspace-write'
        if ($blocked.ExitCode -eq 0) {
            Write-Detail '[FAIL] 未传 -AllowPlaceholders 却返回 exit 0（占位符未被拦截）'
        } else {
            Write-Detail ('[PASS] 未传 -AllowPlaceholders 返回 exit ' + $blocked.ExitCode + '（预期非 0）')
            $hasPlaceholderMsg = ((Test-TextContains -Text $blocked.Output -Expected '占位符') -and (Test-TextContains -Text $blocked.Output -Expected '目标目录'))

            if ($hasPlaceholderMsg) {
                Write-Detail '[PASS] 输出指出命中的占位符内容（<目标目录>）'
                $ok = $true
            } else {
                Write-Detail '[FAIL] 输出未指出命中的占位符内容'
                foreach ($line in @(($blocked.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                    Write-Detail ('       ' + $line.Trim())
                }
            }
        }

        $allowed = Invoke-ValidatorChild -PromptPath $tempBrief -Mode 'workspace-write' -AllowPlaceholders
        if ($allowed.ExitCode -eq 0) {
            Write-Detail '[PASS] 传 -AllowPlaceholders 后返回 exit 0（占位符检查被跳过）'
        } else {
            $ok = $false
            Write-Detail ('[FAIL] 传 -AllowPlaceholders 后仍返回 exit ' + $allowed.ExitCode + '（预期 0）')
        }
    } finally {
        Remove-TempBriefFile -Path $tempBrief
    }

    Write-CaseVerdict -Index 6 -Title $title -Ok $ok
}

# ---------------------------------------------------------------- Case 7

function Test-Case7 {
    $title = '-Mode read-only 且白名单声明写操作时必须返回非 0'
    Write-CaseHeader -Index 7 -Title $title

    $briefContent = @'
# 任务目标

验证只读模式下的写操作白名单会被拦截。

# 允许改动文件白名单

- 修改 `scripts\validate-brief.ps1`

# 禁止触碰边界

- 严禁修改 `README.md`、`docs/` 与 `templates/`。

# 勘察内容与输出要求

输出结论、证据与建议，不执行任何写操作。
'@

    $tempBrief = New-TempBriefFile -Content $briefContent -Prefix 'dsh-brief-readonly-write'
    $ok = $false

    try {
        $blocked = Invoke-ValidatorChild -PromptPath $tempBrief -Mode 'read-only'
        if ($blocked.ExitCode -eq 0) {
            Write-Detail '[FAIL] 只读模式白名单声明写操作却返回 exit 0（漏判）'
        } else {
            Write-Detail ('[PASS] 返回 exit ' + $blocked.ExitCode + '（预期非 0）')
            $hasMsg = ((Test-TextContains -Text $blocked.Output -Expected '只读模式') -and (Test-TextContains -Text $blocked.Output -Expected '不得声明写操作'))

            if ($hasMsg) {
                Write-Detail '[PASS] 输出指出只读模式白名单不得声明写操作'
                $ok = $true
            } else {
                Write-Detail '[FAIL] 输出未命中只读写操作提示'
                foreach ($line in @(($blocked.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                    Write-Detail ('       ' + $line.Trim())
                }
            }
        }
    } finally {
        Remove-TempBriefFile -Path $tempBrief
    }

    Write-CaseVerdict -Index 7 -Title $title -Ok $ok
}

# ---------------------------------------------------------------- Case 8

function Test-Case8 {
    $title = '白名单列表项含 * 通配符或 .. 路径回溯时必须返回非 0'
    Write-CaseHeader -Index 8 -Title $title

    $briefContent = @'
# 任务目标

验证白名单的通配符与路径回溯会被拦截。

# 允许改动文件白名单

- `scripts\*.ps1`
- `..\outside\secret.md`

# 禁止触碰边界

- 严禁修改 `README.md`、`docs/` 与 `templates/`。

# 指定验收命令

Get-ChildItem tests -File
'@

    $tempBrief = New-TempBriefFile -Content $briefContent -Prefix 'dsh-brief-wildcard'
    $ok = $false

    try {
        $blocked = Invoke-ValidatorChild -PromptPath $tempBrief -Mode 'workspace-write'
        if ($blocked.ExitCode -eq 0) {
            Write-Detail '[FAIL] 白名单含 * 通配符或 .. 回溯却返回 exit 0（漏判）'
        } else {
            Write-Detail ('[PASS] 返回 exit ' + $blocked.ExitCode + '（预期非 0）')
            $hasMsg = ((Test-TextContains -Text $blocked.Output -Expected '精确文件路径') -and (Test-TextContains -Text $blocked.Output -Expected '通配符'))

            if ($hasMsg) {
                Write-Detail '[PASS] 输出要求列出精确文件路径并禁止通配符'
                $ok = $true
            } else {
                Write-Detail '[FAIL] 输出未命中精确路径/通配符提示'
                foreach ($line in @(($blocked.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                    Write-Detail ('       ' + $line.Trim())
                }
            }
        }
    } finally {
        Remove-TempBriefFile -Path $tempBrief
    }

    Write-CaseVerdict -Index 8 -Title $title -Ok $ok
}

# ---------------------------------------------------------------- Case 9

function Test-Case9 {
    $title = 'new-brief.ps1 生成任务书骨架（-Goal 生效 / 重名需 -Force）'
    Write-CaseHeader -Index 9 -Title $title

    $generatorPath = Join-Path $repoRoot 'scripts\new-brief.ps1'
    if (-not [System.IO.File]::Exists($generatorPath)) {
        Write-Detail ('[FAIL] 生成脚本不存在: ' + $generatorPath)
        Write-CaseVerdict -Index 9 -Title $title -Ok $false
        return
    }

    $tempDir = Join-Path $env:TEMP ('dsh-brief-new-' + [guid]::NewGuid().ToString('N'))
    $ok = $false

    try {
        [void][System.IO.Directory]::CreateDirectory($tempDir)
        Write-Detail ('[INFO] 临时输出目录: ' + $tempDir)

        $childArgs = @(
            '-NoProfile',
            '-ExecutionPolicy', 'Bypass',
            '-File', $generatorPath,
            '-Type', 'scout',
            '-Name', 'auto-test',
            '-Goal', '测试目标',
            '-OutDir', $tempDir
        )

        # 1) 首次生成必须 exit 0，且文件名符合 <yyyyMMdd>-auto-test.md。
        $first = Invoke-PowerShellChild -ArgumentList $childArgs
        $allOk = $true

        if ($first.ExitCode -eq 0) {
            Write-Detail '[PASS] 首次生成返回 exit 0'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 首次生成返回 exit ' + $first.ExitCode + '（预期 0）')
            foreach ($line in @(($first.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('       ' + $line.Trim())
            }
        }

        $generated = @(Get-ChildItem -Path $tempDir -Filter '*-auto-test.md' -File)
        if ($generated.Count -eq 1) {
            Write-Detail ('[PASS] 已生成唯一任务书: ' + $generated[0].Name)
            if ($generated[0].Name -match '^\d{8}-auto-test\.md$') {
                Write-Detail '[PASS] 文件名为 <yyyyMMdd>-<Name>.md 格式'
            } else {
                $allOk = $false
                Write-Detail ('[FAIL] 文件名不符合 <yyyyMMdd>-<Name>.md: ' + $generated[0].Name)
            }
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 未生成唯一任务书（实际匹配 ' + $generated.Count + ' 个）')
        }

        # 2) 内容必须包含 -Goal 传入的目标文本。
        if ($generated.Count -eq 1) {
            $contentOk = $false
            try {
                $generatedText = [System.IO.File]::ReadAllText($generated[0].FullName, [System.Text.Encoding]::UTF8)
                $generatedText = $generatedText.TrimStart([char]0xFEFF)
                $contentOk = Test-TextContains -Text $generatedText -Expected '测试目标'
            } catch {
                Write-Detail ('[FAIL] 生成文件读取失败: ' + $_.Exception.Message)
            }

            if ($contentOk) {
                Write-Detail '[PASS] 文件内容包含 -Goal 文本（测试目标）'
            } else {
                $allOk = $false
                Write-Detail '[FAIL] 文件内容未包含 -Goal 文本（测试目标）'
            }
        } else {
            $allOk = $false
        }

        # 3) 同名再次生成且不传 -Force 时必须返回非 0。
        $second = Invoke-PowerShellChild -ArgumentList $childArgs
        if ($second.ExitCode -ne 0) {
            Write-Detail ('[PASS] 重名未加 -Force 返回 exit ' + $second.ExitCode + '（预期非 0）')
        } else {
            $allOk = $false
            Write-Detail '[FAIL] 重名未加 -Force 却返回 exit 0（缺少覆盖保护）'
        }

        $ok = $allOk
    } catch {
        Write-Detail ('[FAIL] 用例执行异常: ' + $_.Exception.Message)
        $ok = $false
    } finally {
        if ([System.IO.Directory]::Exists($tempDir)) {
            try {
                [System.IO.Directory]::Delete($tempDir, $true)
                Write-Detail ('[INFO] 临时目录已清理: ' + $tempDir)
            } catch {
                Write-Detail ('[WARN] 临时目录清理失败: ' + $_.Exception.Message)
            }
        }
    }

    Write-CaseVerdict -Index 9 -Title $title -Ok $ok
}

# ---------------------------------------------------------------- Case 10

function Test-Case10 {
    $title = 'dispatch-batch.ps1 写隔离预检（无冲突放行 / 冲突拦截）'
    Write-CaseHeader -Index 10 -Title $title

    $batchPath = Join-Path $repoRoot 'scripts\dispatch-batch.ps1'
    if (-not [System.IO.File]::Exists($batchPath)) {
        Write-Detail ('[FAIL] 批量派发脚本不存在: ' + $batchPath)
        Write-CaseVerdict -Index 10 -Title $title -Ok $false
        return
    }

    # 两份白名单互不冲突的写任务书。
    $disjointA = @'
# 任务目标

验证批量派发在写白名单无冲突时放行。

# 允许改动文件白名单

- `scripts\dispatch-batch.ps1`

# 禁止触碰边界

- 严禁修改 `README.md`、`docs/` 与 `templates/`。

# 指定验收命令

Get-ChildItem tests -File
'@

    $disjointB = @'
# 任务目标

验证批量派发在写白名单无冲突时放行。

# 允许改动文件白名单

- `tests\verify-workflow.ps1`

# 禁止触碰边界

- 严禁修改 `README.md`、`docs/` 与 `templates/`。

# 指定验收命令

Get-ChildItem tests -File
'@

    # 与第二份任务书命中同一路径，必须被写隔离预检拦截。
    $conflictBrief = @'
# 任务目标

验证批量派发在写白名单冲突时拦截。

# 允许改动文件白名单

- `tests\verify-workflow.ps1`

# 禁止触碰边界

- 严禁修改 `README.md`、`docs/` 与 `templates/`。

# 指定验收命令

Get-ChildItem tests -File
'@

    $briefA = $null
    $briefB = $null
    $briefC = $null
    $ok = $false

    try {
        $briefA = New-TempBriefFile -Content $disjointA -Prefix 'dsh-batch-disjoint-a'
        $briefB = New-TempBriefFile -Content $disjointB -Prefix 'dsh-batch-disjoint-b'
        $briefC = New-TempBriefFile -Content $conflictBrief -Prefix 'dsh-batch-conflict-c'
        Write-Detail ('[INFO] 无冲突任务书: ' + [System.IO.Path]::GetFileName($briefA) + ' / ' + [System.IO.Path]::GetFileName($briefB))
        Write-Detail ('[INFO] 冲突任务书: ' + [System.IO.Path]::GetFileName($briefB) + ' / ' + [System.IO.Path]::GetFileName($briefC))

        # powershell.exe -File 的数组参数以逗号拼接为单个 token 传入。
        $disjointArgs = @(
            '-NoProfile',
            '-ExecutionPolicy', 'Bypass',
            '-File', $batchPath,
            '-PromptFiles', ($briefA + ',' + $briefB),
            '-Mode', 'workspace-write',
            '-WorkDir', $repoRoot,
            '-DryRun'
        )
        $disjointResult = Invoke-PowerShellChild -ArgumentList $disjointArgs

        $conflictArgs = @(
            '-NoProfile',
            '-ExecutionPolicy', 'Bypass',
            '-File', $batchPath,
            '-PromptFiles', ($briefB + ',' + $briefC),
            '-Mode', 'workspace-write',
            '-WorkDir', $repoRoot,
            '-DryRun'
        )
        $conflictResult = Invoke-PowerShellChild -ArgumentList $conflictArgs

        $allOk = $true

        # 1) 无冲突：DryRun 必须 exit 0，并输出写隔离预检通过结果。
        if ($disjointResult.ExitCode -eq 0) {
            Write-Detail '[PASS] 无冲突 -DryRun 返回 exit 0'
            if ((Test-TextContains -Text $disjointResult.Output -Expected '写隔离预检') -and (Test-TextContains -Text $disjointResult.Output -Expected '无路径交集')) {
                Write-Detail '[PASS] 输出包含写隔离预检通过结果'
            } else {
                $allOk = $false
                Write-Detail '[FAIL] 输出未包含写隔离预检通过结果'
            }
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 无冲突 -DryRun 返回 exit ' + $disjointResult.ExitCode + '（预期 0）')
            foreach ($line in @(($disjointResult.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('       ' + $line.Trim())
            }
        }

        # 2) 冲突：DryRun 必须被拦截并返回非 0，且指出写隔离冲突。
        if ($conflictResult.ExitCode -ne 0) {
            Write-Detail ('[PASS] 冲突 -DryRun 返回 exit ' + $conflictResult.ExitCode + '（预期非 0）')
            if (Test-TextContains -Text $conflictResult.Output -Expected '写隔离冲突') {
                Write-Detail '[PASS] 输出指出写隔离冲突'
            } else {
                $allOk = $false
                Write-Detail '[FAIL] 输出未指出写隔离冲突'
                foreach ($line in @(($conflictResult.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                    Write-Detail ('       ' + $line.Trim())
                }
            }
        } else {
            $allOk = $false
            Write-Detail '[FAIL] 冲突 -DryRun 返回 exit 0（漏判写隔离冲突）'
            foreach ($line in @(($conflictResult.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('       ' + $line.Trim())
            }
        }

        $ok = $allOk
    } catch {
        Write-Detail ('[FAIL] 用例执行异常: ' + $_.Exception.Message)
        $ok = $false
    } finally {
        if ($null -ne $briefA) {
            Remove-TempBriefFile -Path $briefA
        }
        if ($null -ne $briefB) {
            Remove-TempBriefFile -Path $briefB
        }
        if ($null -ne $briefC) {
            Remove-TempBriefFile -Path $briefC
        }
        Write-Detail '[INFO] 临时任务书已清理'
    }

    Write-CaseVerdict -Index 10 -Title $title -Ok $ok
}

# ---------------------------------------------------------------- Case 11

function Test-Case11 {
    $title = 'dispatch-dsh.ps1 非零退出码中文诊断（exit 53 / 125 升级重跑提示）'
    Write-CaseHeader -Index 11 -Title $title

    $dispatchPath = Join-Path $repoRoot 'scripts\dispatch-dsh.ps1'
    if (-not [System.IO.File]::Exists($dispatchPath)) {
        Write-Detail ('[FAIL] 派发脚本不存在: ' + $dispatchPath)
        Write-CaseVerdict -Index 11 -Title $title -Ok $false
        return
    }

    # 合法只读任务书：可通过 validate-brief.ps1，不触发占位符与写白名单拦截。
    $briefContent = @'
# 任务目标

验证 dispatch-dsh.ps1 在底层看板脚本非零退出时输出中文诊断。

# 允许改动文件白名单

无改动（只读侦察）。

# 禁止触碰边界

- 严禁修改 `README.md` 与 `docs/`。
- 严禁创建、删除或重命名任何文件。

# 指定验收命令

Get-ChildItem tests -File
'@

    # 桩脚本：仅接收派发脚本传入的参数并返回指定退出码，绝不调用真实看板脚本。
    $stubTemplate = @'
[CmdletBinding()]
param(
    [string]$PromptFile,
    [string]$Title,
    [string]$WorkDir,
    [string]$Mode,
    [string]$Project,
    [string]$Provider,
    [string]$Model,
    [string]$ReasoningEffort,
    [string]$TimeoutSec,
    [switch]$Escalated,
    [string]$TaskKey = '',
    [Parameter(ValueFromRemainingArguments = $true)][object[]]$ExtraArgs
)

Write-Output "[STUB] simulated watch script exit __EXIT_CODE__"
exit __EXIT_CODE__
'@

    $tempBrief = New-TempBriefFile -Content $briefContent -Prefix 'dsh-brief-diag'
    $stub53 = Join-Path $env:TEMP ('dsh-watch-stub-53-' + [guid]::NewGuid().ToString('N') + '.ps1')
    $stub125 = Join-Path $env:TEMP ('dsh-watch-stub-125-' + [guid]::NewGuid().ToString('N') + '.ps1')
    $tmpOut = Join-Path $env:TEMP ('dsh-diag-out-' + [guid]::NewGuid().ToString('N'))
    $ok = $false

    try {
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        [System.IO.File]::WriteAllText($stub53, ($stubTemplate.Replace('__EXIT_CODE__', '53')), $utf8Bom)
        [System.IO.File]::WriteAllText($stub125, ($stubTemplate.Replace('__EXIT_CODE__', '125')), $utf8Bom)
        [void][System.IO.Directory]::CreateDirectory($tmpOut)
        Write-Detail ('[INFO] 临时任务书: ' + [System.IO.Path]::GetFileName($tempBrief))
        Write-Detail ('[INFO] 桩脚本: ' + [System.IO.Path]::GetFileName($stub53) + ' / ' + [System.IO.Path]::GetFileName($stub125))
        Write-Detail ('[INFO] 临时输出根目录: ' + $tmpOut)

        $allOk = $true

        # 1) 桩返回 53：必须透传 exit 53，并给出 Magpie 网关可达性诊断。
        $args53 = @(
            '-NoProfile',
            '-ExecutionPolicy', 'Bypass',
            '-File', $dispatchPath,
            '-PromptFile', $tempBrief,
            '-Title', '诊断桩53',
            '-WatchScript', $stub53,
            '-OutputRoot', $tmpOut,
            '-SkipModelCheck',
            '-DisableFallback'
        )
        $result53 = Invoke-PowerShellChild -ArgumentList $args53

        if ($result53.ExitCode -eq 53) {
            Write-Detail '[PASS] 桩 exit 53 已原样透传（exit 53）'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 桩 exit 53 透传错误：实际 exit ' + $result53.ExitCode + '（预期 53）')
        }

        if (Test-TextContains -Text $result53.Output -Expected '127.0.0.1:3425') {
            Write-Detail '[PASS] 输出包含网关地址 127.0.0.1:3425 中文诊断'
        } else {
            $allOk = $false
            Write-Detail '[FAIL] 输出未包含网关地址 127.0.0.1:3425'
        }

        # 2) 桩返回 125：必须透传 exit 125，并给出熔断提示与可复制的升级重跑命令。
        $args125 = @(
            '-NoProfile',
            '-ExecutionPolicy', 'Bypass',
            '-File', $dispatchPath,
            '-PromptFile', $tempBrief,
            '-Title', '诊断桩125',
            '-WatchScript', $stub125,
            '-OutputRoot', $tmpOut,
            '-SkipModelCheck',
            '-DisableFallback'
        )
        $result125 = Invoke-PowerShellChild -ArgumentList $args125

        if ($result125.ExitCode -eq 125) {
            Write-Detail '[PASS] 桩 exit 125 已原样透传（exit 125）'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 桩 exit 125 透传错误：实际 exit ' + $result125.ExitCode + '（预期 125）')
        }

        $hasFuseHint = ((Test-TextContains -Text $result125.Output -Expected '熔断') -and (Test-TextContains -Text $result125.Output -Expected 'exit 125'))
        if ($hasFuseHint) {
            Write-Detail '[PASS] 输出包含 125 思考超时熔断提示'
        } else {
            $allOk = $false
            Write-Detail '[FAIL] 输出未包含 125 思考超时熔断提示'
        }

        $hasUpgradeArgs = ((Test-TextContains -Text $result125.Output -Expected 'codex/gpt-6-luna') -and
            (Test-TextContains -Text $result125.Output -Expected '-ReasoningEffort low') -and
            (Test-TextContains -Text $result125.Output -Expected '-TimeoutSec 600'))
        if ($hasUpgradeArgs) {
            Write-Detail '[PASS] 输出包含升级重跑命令（-Model codex/gpt-6-luna -ReasoningEffort low -TimeoutSec 600）'
        } else {
            $allOk = $false
            Write-Detail '[FAIL] 输出未包含完整的升级重跑命令参数'
        }

        if (-not $allOk) {
            foreach ($line in @(($result53.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('   [53]  ' + $line.Trim())
            }
            foreach ($line in @(($result125.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('   [125] ' + $line.Trim())
            }
        }

        $ok = $allOk
    } catch {
        Write-Detail ('[FAIL] 用例执行异常: ' + $_.Exception.Message)
        $ok = $false
    } finally {
        Remove-TempBriefFile -Path $tempBrief
        Remove-TempBriefFile -Path $stub53
        Remove-TempBriefFile -Path $stub125
        if ([System.IO.Directory]::Exists($tmpOut)) {
            try {
                [System.IO.Directory]::Delete($tmpOut, $true)
            } catch {
                Write-Detail ('[WARN] 临时输出目录清理失败: ' + $_.Exception.Message)
            }
        }
        Write-Detail '[INFO] 临时任务书、桩脚本与输出目录已清理'
    }

    Write-CaseVerdict -Index 11 -Title $title -Ok $ok
}

# ---------------------------------------------------------------- Case 12

function Test-Case12 {
    $title = '回执蒸馏与日志落盘（final 回执 / Token 统计 / 噪音剔除 / 归档三件套）'
    Write-CaseHeader -Index 12 -Title $title

    $dispatchPath = Join-Path $repoRoot 'scripts\dispatch-dsh.ps1'
    if (-not [System.IO.File]::Exists($dispatchPath)) {
        Write-Detail ('[FAIL] 派发脚本不存在: ' + $dispatchPath)
        Write-CaseVerdict -Index 12 -Title $title -Ok $false
        return
    }

    $briefContent = @'
# 任务目标

验证回执蒸馏与日志落盘。

# 允许改动文件白名单

无改动（只读侦察）。

# 禁止触碰边界

- 严禁修改 `README.md` 与 `docs/`。
- 严禁创建、删除或重命名任何文件。

# 指定验收命令

Get-ChildItem tests -File
'@

    $stubContent = @'
[CmdletBinding()]
param(
    [string]$PromptFile,
    [string]$Title,
    [string]$WorkDir,
    [string]$Mode,
    [string]$Project,
    [string]$Provider,
    [string]$Model,
    [string]$ReasoningEffort,
    [string]$TimeoutSec,
    [switch]$Escalated,
    [string]$TaskKey = '',
    [Parameter(ValueFromRemainingArguments = $true)][object[]]$ExtraArgs
)

$noise = 'NOISE-SHOULD-NOT-APPEAR-' + ('ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789' * 60)
Write-Output ('{"type":"tool_result","tool_use_id":"t1","content":[{"type":"text","text":"' + $noise + '"}]}')
Write-Output '{"type":"step_end","usage":{"inputTokens":123,"outputTokens":45,"cacheReadTokens":6}}'
Write-Output '{"type":"final","text":"RECEIPT-MARKER-DELIVERY-RECEIPT","reason":"complete"}'
exit 0
'@

    $tmpOut = Join-Path $env:TEMP ('dsh-distill-out-' + [guid]::NewGuid().ToString('N'))
    $tempBrief = $null
    $stub = $null
    $ok = $false

    try {
        [void][System.IO.Directory]::CreateDirectory($tmpOut)
        $tempBrief = New-TempBriefFile -Content $briefContent -Prefix 'dsh-brief-distill'
        $stub = Join-Path $env:TEMP ('dsh-distill-stub-' + [guid]::NewGuid().ToString('N') + '.ps1')
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        [System.IO.File]::WriteAllText($stub, $stubContent, $utf8Bom)

        $childArgs = @(
            '-NoProfile',
            '-ExecutionPolicy', 'Bypass',
            '-File', $dispatchPath,
            '-PromptFile', $tempBrief,
            '-Title', 'case12-distill',
            '-WatchScript', $stub,
            '-OutputRoot', $tmpOut,
            '-SkipModelCheck'
        )
        $result = Invoke-PowerShellChild -ArgumentList $childArgs

        $allOk = $true

        if ($result.ExitCode -eq 0) {
            Write-Detail '[PASS] 派发返回 exit 0'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 派发返回 exit ' + $result.ExitCode + '（预期 0）')
        }

        if (Test-TextContains -Text $result.Output -Expected 'RECEIPT-MARKER-DELIVERY-RECEIPT') {
            Write-Detail '[PASS] 输出包含 final 回执文本（RECEIPT-MARKER-DELIVERY-RECEIPT）'
        } else {
            $allOk = $false
            Write-Detail '[FAIL] 输出未包含 final 回执文本'
        }

        if (Test-TextContains -Text $result.Output -Expected 'Token:') {
            Write-Detail '[PASS] 输出包含 Token: 统计'
        } else {
            $allOk = $false
            Write-Detail '[FAIL] 输出未包含 Token: 统计'
        }

        if (Test-TextContains -Text $result.Output -Expected 'NOISE-SHOULD-NOT-APPEAR') {
            $allOk = $false
            Write-Detail '[FAIL] 输出包含中间噪音文本（应被蒸馏剔除）'
        } else {
            Write-Detail '[PASS] 输出未包含中间噪音文本'
        }

        $briefCount = @(Get-ChildItem -Path $tmpOut -Recurse -Filter 'brief.md' -File).Count
        $rawCount = @(Get-ChildItem -Path $tmpOut -Recurse -Filter 'raw.log' -File).Count
        $receiptCount = @(Get-ChildItem -Path $tmpOut -Recurse -Filter 'receipt.md' -File).Count

        if (($briefCount -ge 1) -and ($rawCount -ge 1) -and ($receiptCount -ge 1)) {
            Write-Detail '[PASS] 归档目录已生成 brief.md / raw.log / receipt.md'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 归档三件套缺失（brief=' + $briefCount + ' raw=' + $rawCount + ' receipt=' + $receiptCount + '）')
        }

        if (-not $allOk) {
            foreach ($line in @(($result.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('       ' + $line.Trim())
            }
        }

        $ok = $allOk
    } catch {
        Write-Detail ('[FAIL] 用例执行异常: ' + $_.Exception.Message)
        $ok = $false
    } finally {
        if ($null -ne $tempBrief) {
            Remove-TempBriefFile -Path $tempBrief
        }
        if ($null -ne $stub) {
            Remove-TempBriefFile -Path $stub
        }
        if ([System.IO.Directory]::Exists($tmpOut)) {
            try {
                [System.IO.Directory]::Delete($tmpOut, $true)
            } catch {
            }
        }
        Write-Detail '[INFO] 临时产物已清理'
    }

    Write-CaseVerdict -Index 12 -Title $title -Ok $ok
}

# ---------------------------------------------------------------- Case 13

function Test-Case13 {
    $title = '骨架地图生成与预算上限（-MaxLines 截断）'
    Write-CaseHeader -Index 13 -Title $title

    $mapPath = Join-Path $repoRoot 'scripts\build-repomap.ps1'
    if (-not [System.IO.File]::Exists($mapPath)) {
        Write-Detail ('[FAIL] 骨架地图脚本不存在: ' + $mapPath)
        Write-CaseVerdict -Index 13 -Title $title -Ok $false
        return
    }

    $tmpMap = Join-Path $env:TEMP ('dsh-repomap-' + [guid]::NewGuid().ToString('N') + '.md')
    $ok = $false

    try {
        $childArgs = @(
            '-NoProfile',
            '-ExecutionPolicy', 'Bypass',
            '-File', $mapPath,
            '-OutFile', $tmpMap,
            '-MaxLines', '60'
        )
        $result = Invoke-PowerShellChild -ArgumentList $childArgs

        $allOk = $true

        if ($result.ExitCode -eq 0) {
            Write-Detail '[PASS] 生成返回 exit 0'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 生成返回 exit ' + $result.ExitCode + '（预期 0）')
        }

        if ([System.IO.File]::Exists($tmpMap)) {
            Write-Detail '[PASS] 地图文件已生成'
        } else {
            $allOk = $false
            Write-Detail '[FAIL] 地图文件未生成'
        }

        if ([System.IO.File]::Exists($tmpMap)) {
            $mapLines = @([System.IO.File]::ReadAllLines($tmpMap, [System.Text.Encoding]::UTF8))
            if ($mapLines.Count -le 60) {
                Write-Detail ('[PASS] 行数 ' + $mapLines.Count + ' <= 60')
            } else {
                $allOk = $false
                Write-Detail ('[FAIL] 行数 ' + $mapLines.Count + ' > 60')
            }

            $mapText = [System.IO.File]::ReadAllText($tmpMap, [System.Text.Encoding]::UTF8)
            if (Test-TextContains -Text $mapText -Expected 'dispatch-dsh.ps1') {
                Write-Detail '[PASS] 地图包含 dispatch-dsh.ps1'
            } else {
                $allOk = $false
                Write-Detail '[FAIL] 地图未包含 dispatch-dsh.ps1'
            }

            if (Test-TextContains -Text $mapText -Expected 'function') {
                Write-Detail '[PASS] 地图包含 function 符号'
            } else {
                $allOk = $false
                Write-Detail '[FAIL] 地图未包含 function 符号'
            }
        }

        if (-not $allOk) {
            foreach ($line in @(($result.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('       ' + $line.Trim())
            }
        }

        $ok = $allOk
    } catch {
        Write-Detail ('[FAIL] 用例执行异常: ' + $_.Exception.Message)
        $ok = $false
    } finally {
        if ([System.IO.File]::Exists($tmpMap)) {
            try {
                [System.IO.File]::Delete($tmpMap)
            } catch {
            }
        }
    }

    Write-CaseVerdict -Index 13 -Title $title -Ok $ok
}

# ---------------------------------------------------------------- Case 14

function Test-Case14 {
    $title = '体积软告警 / 严格门禁 / -ContextFrom 上下文注入'
    Write-CaseHeader -Index 14 -Title $title

    $validatorPath = Join-Path $repoRoot 'scripts\validate-brief.ps1'
    $generatorPath = Join-Path $repoRoot 'scripts\new-brief.ps1'
    if ((-not [System.IO.File]::Exists($validatorPath)) -or (-not [System.IO.File]::Exists($generatorPath))) {
        Write-Detail '[FAIL] validate-brief.ps1 或 new-brief.ps1 不存在'
        Write-CaseVerdict -Index 14 -Title $title -Ok $false
        return
    }

    $tempBrief = $null
    $tmpCtx = $null
    $tmpDir = $null
    $ok = $false

    try {
        $padding = New-Object 'System.Collections.Generic.List[string]'
        for ($i = 1; $i -le 30; $i++) {
            $padding.Add('- 体积填充行 ' + $i + '：本行仅用于撑大任务书行数，确保超过软上限。')
        }

        $briefLines = @(
            '# 任务目标',
            '',
            '验证体积软告警与严格门禁拦截。'
        )
        $briefLines = $briefLines + $padding.ToArray()
        $briefLines = $briefLines + @(
            '',
            '# 允许改动文件白名单',
            '',
            '- `tests/verify-workflow.ps1`',
            '',
            '# 禁止触碰边界',
            '',
            '- 严禁修改 `README.md`、`docs/` 与 `templates/`。',
            '',
            '# 指定验收命令',
            '',
            '在 `d:\Workspaces\反重力指挥dsh` 执行：',
            '',
            '```powershell',
            'Get-ChildItem tests -File',
            '```'
        )

        $tempBrief = New-TempBriefFile -Content ($briefLines -join "`r`n") -Prefix 'dsh-brief-size'

        $allOk = $true

        # 1) 体积软告警：-MaxLines 20 默认仅 WARN，exit 0。
        $softArgs = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', $validatorPath,
            '-PromptFile', $tempBrief,
            '-Mode', 'workspace-write',
            '-MaxLines', '20'
        )
        $soft = Invoke-PowerShellChild -ArgumentList $softArgs
        if (($soft.ExitCode -eq 0) -and (Test-TextContains -Text $soft.Output -Expected '[WARN]')) {
            Write-Detail '[PASS] 超 20 行默认返回 exit 0 且含 [WARN]'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 超 20 行软告警断言失败（exit=' + $soft.ExitCode + '）')
        }

        # 2) -StrictSize 严格门禁：返回非 0。
        $strictSizeArgs = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', $validatorPath,
            '-PromptFile', $tempBrief,
            '-Mode', 'workspace-write',
            '-MaxLines', '20',
            '-StrictSize'
        )
        $strictSize = Invoke-PowerShellChild -ArgumentList $strictSizeArgs
        if ($strictSize.ExitCode -ne 0) {
            Write-Detail ('[PASS] -StrictSize 返回 exit ' + $strictSize.ExitCode + '（预期非 0）')
        } else {
            $allOk = $false
            Write-Detail '[FAIL] -StrictSize 仍返回 exit 0（未拦截超限体积）'
        }

        # 3) 缺少「# 回执要求」默认仅 WARN，exit 0。
        $receiptSoftArgs = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', $validatorPath,
            '-PromptFile', $tempBrief,
            '-Mode', 'workspace-write'
        )
        $receiptSoft = Invoke-PowerShellChild -ArgumentList $receiptSoftArgs
        if (($receiptSoft.ExitCode -eq 0) -and (Test-TextContains -Text $receiptSoft.Output -Expected '[WARN]')) {
            Write-Detail '[PASS] 缺少「# 回执要求」默认返回 exit 0 且含 [WARN]'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 缺少「# 回执要求」默认断言失败（exit=' + $receiptSoft.ExitCode + '）')
        }

        # 4) -StrictReceipt 严格门禁：返回非 0。
        $strictReceiptArgs = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', $validatorPath,
            '-PromptFile', $tempBrief,
            '-Mode', 'workspace-write',
            '-StrictReceipt'
        )
        $strictReceipt = Invoke-PowerShellChild -ArgumentList $strictReceiptArgs
        if ($strictReceipt.ExitCode -ne 0) {
            Write-Detail ('[PASS] -StrictReceipt 返回 exit ' + $strictReceipt.ExitCode + '（预期非 0）')
        } else {
            $allOk = $false
            Write-Detail '[FAIL] -StrictReceipt 仍返回 exit 0（未拦截缺失回执要求）'
        }

        # 5) -ContextFrom 注入：70 行上下文 → 前 60 行 + 截断省略提示。
        $tmpDir = Join-Path $env:TEMP ('dsh-brief-ctx-' + [guid]::NewGuid().ToString('N'))
        [void][System.IO.Directory]::CreateDirectory($tmpDir)
        $tmpCtx = Join-Path $env:TEMP ('dsh-ctx-' + [guid]::NewGuid().ToString('N') + '.txt')
        $ctxLines = New-Object 'System.Collections.Generic.List[string]'
        for ($i = 1; $i -le 70; $i++) {
            $ctxLines.Add('上下文行 ' + $i + '：这是用于验证 -ContextFrom 截断注入的填充内容。')
        }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($tmpCtx, ($ctxLines -join "`r`n"), $utf8NoBom)

        $ctxArgs = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', $generatorPath,
            '-Type', 'task',
            '-Name', 'ctx-test',
            '-OutDir', $tmpDir,
            '-ContextFrom', $tmpCtx
        )
        $ctxResult = Invoke-PowerShellChild -ArgumentList $ctxArgs

        if ($ctxResult.ExitCode -eq 0) {
            Write-Detail '[PASS] new-brief.ps1 -ContextFrom 返回 exit 0'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] new-brief.ps1 -ContextFrom 返回 exit ' + $ctxResult.ExitCode + '（预期 0）')
        }

        $generated = @(Get-ChildItem -Path $tmpDir -Filter '*-ctx-test.md' -File)
        if ($generated.Count -eq 1) {
            $genText = [System.IO.File]::ReadAllText($generated[0].FullName, [System.Text.Encoding]::UTF8)
            $genText = $genText.TrimStart([char]0xFEFF)
            if ((Test-TextContains -Text $genText -Expected '# 上下文包') -and
                (Test-TextContains -Text $genText -Expected '已省略后续内容')) {
                Write-Detail '[PASS] 生成文件含「# 上下文包」与截断省略提示'
            } else {
                $allOk = $false
                Write-Detail '[FAIL] 生成文件未含「# 上下文包」或截断省略提示'
            }
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 未生成唯一 ctx-test 任务书（匹配 ' + $generated.Count + ' 个）')
        }

        if (-not $allOk) {
            foreach ($line in @(($soft.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('  [soft]  ' + $line.Trim())
            }
            foreach ($line in @(($strictSize.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('  [size]  ' + $line.Trim())
            }
            foreach ($line in @(($strictReceipt.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('  [rcpt]  ' + $line.Trim())
            }
            foreach ($line in @(($ctxResult.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('  [ctx]   ' + $line.Trim())
            }
        }

        $ok = $allOk
    } catch {
        Write-Detail ('[FAIL] 用例执行异常: ' + $_.Exception.Message)
        $ok = $false
    } finally {
        if ($null -ne $tempBrief) {
            Remove-TempBriefFile -Path $tempBrief
        }
        if ($null -ne $tmpCtx) {
            if ([System.IO.File]::Exists($tmpCtx)) {
                try {
                    [System.IO.File]::Delete($tmpCtx)
                } catch {
                }
            }
        }
        if ($null -ne $tmpDir) {
            if ([System.IO.Directory]::Exists($tmpDir)) {
                try {
                    [System.IO.Directory]::Delete($tmpDir, $true)
                } catch {
                }
            }
        }
        Write-Detail '[INFO] 临时产物已清理'
    }

    Write-CaseVerdict -Index 14 -Title $title -Ok $ok
}

# ---------------------------------------------------------------- Case 15

function Test-Case15 {
    $title = '派发账本与两败自动熔断（exit 126 熔断 / -ResetCircuit 放行）'
    Write-CaseHeader -Index 15 -Title $title

    $dispatchPath = Join-Path $repoRoot 'scripts\dispatch-dsh.ps1'
    if (-not [System.IO.File]::Exists($dispatchPath)) {
        Write-Detail ('[FAIL] 派发脚本不存在: ' + $dispatchPath)
        Write-CaseVerdict -Index 15 -Title $title -Ok $false
        return
    }

    $briefContent = @'
# 任务目标

验证派发账本与两败自动熔断。

# 允许改动文件白名单

无改动（只读侦察）。

# 禁止触碰边界

- 严禁修改 `README.md` 与 `docs/`。
- 严禁创建、删除或重命名任何文件。

# 指定验收命令

Get-ChildItem tests -File
'@

    $stubFailContent = @'
[CmdletBinding()]
param(
    [string]$PromptFile,
    [string]$Title,
    [string]$WorkDir,
    [string]$Mode,
    [string]$Project,
    [string]$Provider,
    [string]$Model,
    [string]$ReasoningEffort,
    [string]$TimeoutSec,
    [switch]$Escalated,
    [string]$TaskKey = '',
    [Parameter(ValueFromRemainingArguments = $true)][object[]]$ExtraArgs
)

Write-Output "[STUB] simulated failure"
exit 1
'@

    $stubOkContent = @'
[CmdletBinding()]
param(
    [string]$PromptFile,
    [string]$Title,
    [string]$WorkDir,
    [string]$Mode,
    [string]$Project,
    [string]$Provider,
    [string]$Model,
    [string]$ReasoningEffort,
    [string]$TimeoutSec,
    [switch]$Escalated,
    [string]$TaskKey = '',
    [Parameter(ValueFromRemainingArguments = $true)][object[]]$ExtraArgs
)

Write-Output "[STUB] simulated success"
exit 0
'@

    $tmpOut = Join-Path $env:TEMP ('dsh-circuit-out-' + [guid]::NewGuid().ToString('N'))
    $tempBrief = $null
    $stubFail = $null
    $stubOk = $null
    $ok = $false

    try {
        [void][System.IO.Directory]::CreateDirectory($tmpOut)
        $tempBrief = New-TempBriefFile -Content $briefContent -Prefix 'dsh-brief-circuit'
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        $stubFail = Join-Path $env:TEMP ('dsh-circuit-stub-fail-' + [guid]::NewGuid().ToString('N') + '.ps1')
        $stubOk = Join-Path $env:TEMP ('dsh-circuit-stub-ok-' + [guid]::NewGuid().ToString('N') + '.ps1')
        [System.IO.File]::WriteAllText($stubFail, $stubFailContent, $utf8Bom)
        [System.IO.File]::WriteAllText($stubOk, $stubOkContent, $utf8Bom)

        $failArgs = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', $dispatchPath,
            '-PromptFile', $tempBrief,
            '-Title', 'case15-fail',
            '-WatchScript', $stubFail,
            '-OutputRoot', $tmpOut,
            '-TaskKey', 'case15-key',
            '-SkipModelCheck',
            '-DisableFallback'
        )

        $r1 = Invoke-PowerShellChild -ArgumentList $failArgs
        $r2 = Invoke-PowerShellChild -ArgumentList $failArgs

        $allOk = $true

        if (($r1.ExitCode -eq 1) -and ($r2.ExitCode -eq 1)) {
            Write-Detail '[PASS] 两次派发均原样透传 exit 1'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 两次派发退出码异常（r1=' + $r1.ExitCode + ' r2=' + $r2.ExitCode + '）')
        }

        $ledgerPath = Join-Path $tmpOut 'runs.jsonl'
        $runCount = 0
        if ([System.IO.File]::Exists($ledgerPath)) {
            $ledgerLines = [System.IO.File]::ReadAllLines($ledgerPath, [System.Text.Encoding]::UTF8)
            foreach ($ledgerLine in $ledgerLines) {
                $trimmed = $ledgerLine.Trim()
                if ($trimmed.Length -eq 0) {
                    continue
                }
                $entry = $null
                try {
                    $entry = $trimmed | ConvertFrom-Json
                } catch {
                    $entry = $null
                }
                if ($null -eq $entry) {
                    continue
                }
                $ev = $entry.PSObject.Properties['event']
                if (($null -ne $ev) -and (([string]$ev.Value) -eq 'run')) {
                    $runCount = $runCount + 1
                }
            }
        }

        if ($runCount -eq 2) {
            Write-Detail '[PASS] runs.jsonl 生成 2 条 run 记录'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] runs.jsonl run 记录数 = ' + $runCount + '（预期 2）')
        }

        $r3 = Invoke-PowerShellChild -ArgumentList $failArgs
        if ($r3.ExitCode -eq 126) {
            Write-Detail '[PASS] 第 3 次同 TaskKey 熔断返回 exit 126'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 第 3 次退出码 = ' + $r3.ExitCode + '（预期 126）')
        }

        if (Test-TextContains -Text $r3.Output -Expected '[CIRCUIT-OPEN]') {
            Write-Detail '[PASS] 熔断输出包含 [CIRCUIT-OPEN]'
        } else {
            $allOk = $false
            Write-Detail '[FAIL] 熔断输出未包含 [CIRCUIT-OPEN]'
        }

        $resetArgs = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', $dispatchPath,
            '-PromptFile', $tempBrief,
            '-Title', 'case15-reset',
            '-WatchScript', $stubOk,
            '-OutputRoot', $tmpOut,
            '-TaskKey', 'case15-key',
            '-ResetCircuit',
            '-SkipModelCheck',
            '-DisableFallback'
        )
        $r4 = Invoke-PowerShellChild -ArgumentList $resetArgs
        if ($r4.ExitCode -eq 0) {
            Write-Detail '[PASS] -ResetCircuit 后放行返回 exit 0'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] -ResetCircuit 后退出码 = ' + $r4.ExitCode + '（预期 0）')
        }

        if (-not $allOk) {
            foreach ($line in @(($r3.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('  [r3]  ' + $line.Trim())
            }
            foreach ($line in @(($r4.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('  [r4]  ' + $line.Trim())
            }
        }

        $ok = $allOk
    } catch {
        Write-Detail ('[FAIL] 用例执行异常: ' + $_.Exception.Message)
        $ok = $false
    } finally {
        if ($null -ne $tempBrief) {
            Remove-TempBriefFile -Path $tempBrief
        }
        if ($null -ne $stubFail) {
            Remove-TempBriefFile -Path $stubFail
        }
        if ($null -ne $stubOk) {
            Remove-TempBriefFile -Path $stubOk
        }
        if ([System.IO.Directory]::Exists($tmpOut)) {
            try {
                [System.IO.Directory]::Delete($tmpOut, $true)
            } catch {
            }
        }
        Write-Detail '[INFO] 临时产物已清理'
    }

    Write-CaseVerdict -Index 15 -Title $title -Ok $ok
}

# ---------------------------------------------------------------- Case 16

function Test-Case16 {
    $title = '两阶段交付验收与命令降噪封装（越界拦截 / 降噪透传）'
    Write-CaseHeader -Index 16 -Title $title

    $verifyPath = Join-Path $repoRoot 'scripts\verify-delivery.ps1'
    $compactPath = Join-Path $repoRoot 'scripts\run-compact-cmd.ps1'
    if ((-not [System.IO.File]::Exists($verifyPath)) -or (-not [System.IO.File]::Exists($compactPath))) {
        Write-Detail '[FAIL] verify-delivery.ps1 或 run-compact-cmd.ps1 不存在'
        Write-CaseVerdict -Index 16 -Title $title -Ok $false
        return
    }

    $scoutTemplate = Join-Path $repoRoot 'templates\scout-brief.template.md'

    $writeBrief = @'
# 任务目标

验证两阶段交付验收越界拦截。

# 允许改动文件白名单

- `scripts/a.ps1`

# 禁止触碰边界

- 严禁修改 `README.md`、`docs/` 与 `templates/`。

# 指定验收命令

Get-ChildItem tests -File
'@

    $stubContent = @'
for ($i = 1; $i -le 30; $i++) {
    Write-Output ("line " + $i)
}
exit 7
'@

    $tempBrief = $null
    $stub = $null
    $tmpLog = $null
    $ok = $false

    try {
        $tempBrief = New-TempBriefFile -Content $writeBrief -Prefix 'dsh-brief-verify'
        $stub = Join-Path $env:TEMP ('dsh-compact-stub-' + [guid]::NewGuid().ToString('N') + '.ps1')
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        [System.IO.File]::WriteAllText($stub, $stubContent, $utf8Bom)
        $tmpLog = Join-Path $env:TEMP ('dsh-cmdlog-' + [guid]::NewGuid().ToString('N'))

        $allOk = $true

        $oobArgs = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', $verifyPath,
            '-PromptFile', $tempBrief,
            '-WorkDir', $repoRoot,
            '-ChangedFiles', 'scripts/b.ps1'
        )
        $oob = Invoke-PowerShellChild -ArgumentList $oobArgs
        if ($oob.ExitCode -ne 0) {
            Write-Detail ('[PASS] 越界变更返回 exit ' + $oob.ExitCode + '（预期非 0）')
        } else {
            $allOk = $false
            Write-Detail '[FAIL] 越界变更仍返回 exit 0（未拦截）'
        }

        $emptyArgs = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', $verifyPath,
            '-PromptFile', $scoutTemplate,
            '-WorkDir', $repoRoot,
            '-ChangedFiles', '@()'
        )
        $empty = Invoke-PowerShellChild -ArgumentList $emptyArgs
        if ($empty.ExitCode -eq 0) {
            Write-Detail '[PASS] 空变更 + scout 模板返回 exit 0'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 空变更 + scout 模板返回 exit ' + $empty.ExitCode + '（预期 0）')
        }

        $compactArgs = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', $compactPath,
            '-FilePath', 'powershell.exe',
            '-ArgumentList', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $stub,
            '-LogDir', $tmpLog,
            '-MaxFailLines', '12'
        )
        $compact = Invoke-PowerShellChild -ArgumentList $compactArgs

        if ($compact.ExitCode -eq 7) {
            Write-Detail '[PASS] run-compact-cmd 原样透传 exit 7'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] run-compact-cmd 退出码 = ' + $compact.ExitCode + '（预期 7）')
        }

        if ([System.IO.Directory]::Exists($tmpLog)) {
            $logFiles = @(Get-ChildItem -Path $tmpLog -Filter '*.log' -File)
            if ($logFiles.Count -ge 1) {
                Write-Detail '[PASS] 日志文件已生成'
            } else {
                $allOk = $false
                Write-Detail '[FAIL] 日志目录下未生成 .log 文件'
            }
        } else {
            $allOk = $false
            Write-Detail '[FAIL] 日志目录未创建'
        }

        if (Test-TextContains -Text $compact.Output -Expected '已压缩') {
            Write-Detail '[PASS] 输出已被压缩'
        } else {
            $allOk = $false
            Write-Detail '[FAIL] 输出未体现压缩'
        }

        if (-not $allOk) {
            foreach ($line in @(($oob.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('  [oob]     ' + $line.Trim())
            }
            foreach ($line in @(($empty.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('  [empty]   ' + $line.Trim())
            }
            foreach ($line in @(($compact.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('  [compact] ' + $line.Trim())
            }
        }

        $ok = $allOk
    } catch {
        Write-Detail ('[FAIL] 用例执行异常: ' + $_.Exception.Message)
        $ok = $false
    } finally {
        if ($null -ne $tempBrief) {
            Remove-TempBriefFile -Path $tempBrief
        }
        if ($null -ne $stub) {
            Remove-TempBriefFile -Path $stub
        }
        if ($null -ne $tmpLog) {
            if ([System.IO.Directory]::Exists($tmpLog)) {
                try {
                    [System.IO.Directory]::Delete($tmpLog, $true)
                } catch {
                }
            }
        }
        Write-Detail '[INFO] 临时产物已清理'
    }

    Write-CaseVerdict -Index 16 -Title $title -Ok $ok
}

# ---------------------------------------------------------------- Case 17

function Test-Case17 {
    $title = '批量 -UseWorktree -DryRun 预览与账本汇总'
    Write-CaseHeader -Index 17 -Title $title

    $batchPath = Join-Path $repoRoot 'scripts\dispatch-batch.ps1'
    $summaryPath = Join-Path $repoRoot 'scripts\summarize-runs.ps1'
    if ((-not [System.IO.File]::Exists($batchPath)) -or (-not [System.IO.File]::Exists($summaryPath))) {
        Write-Detail '[FAIL] dispatch-batch.ps1 或 summarize-runs.ps1 不存在'
        Write-CaseVerdict -Index 17 -Title $title -Ok $false
        return
    }

    $disjointA = @'
# 任务目标

验证批量 worktree 预览。

# 允许改动文件白名单

- `scripts/dispatch-batch.ps1`

# 禁止触碰边界

- 严禁修改 `README.md`、`docs/` 与 `templates/`。

# 指定验收命令

Get-ChildItem tests -File
'@

    $disjointB = @'
# 任务目标

验证批量 worktree 预览。

# 允许改动文件白名单

- `tests/verify-workflow.ps1`

# 禁止触碰边界

- 严禁修改 `README.md`、`docs/` 与 `templates/`。

# 指定验收命令

Get-ChildItem tests -File
'@

    $briefA = $null
    $briefB = $null
    $tmpLedger = $null
    $tmpSummary = $null
    $ok = $false

    try {
        $briefA = New-TempBriefFile -Content $disjointA -Prefix 'dsh-batch-wt-a'
        $briefB = New-TempBriefFile -Content $disjointB -Prefix 'dsh-batch-wt-b'

        $allOk = $true

        $batchArgs = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', $batchPath,
            '-PromptFiles', ($briefA + ',' + $briefB),
            '-Mode', 'workspace-write',
            '-WorkDir', $repoRoot,
            '-UseWorktree',
            '-DryRun'
        )
        $batch = Invoke-PowerShellChild -ArgumentList $batchArgs

        if ($batch.ExitCode -eq 0) {
            Write-Detail '[PASS] 批量 -UseWorktree -DryRun 返回 exit 0'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 批量 -UseWorktree -DryRun 返回 exit ' + $batch.ExitCode + '（预期 0）')
        }

        if ((Test-TextContains -Text $batch.Output -Expected 'Worktree') -and
            (Test-TextContains -Text $batch.Output -Expected '已启用')) {
            Write-Detail '[PASS] 预览包含 worktree 路径提示'
        } else {
            $allOk = $false
            Write-Detail '[FAIL] 预览未包含 worktree 路径提示'
        }

        $record1 = [ordered]@{
            timestamp = '2026-01-01T10:00:00+08:00'
            event = 'run'
            taskKey = 'case17-key'
            title = 'case17-task-a'
            project = 'p'
            mode = 'workspace-write'
            provider = 'magpie'
            model = 'auto/deepseek-v4.1-flash'
            reasoningEffort = 'off'
            timeoutSec = 300
            exitCode = 1
            durationSec = 1.5
            inputTokens = 100
            outputTokens = 20
            cacheReadTokens = 0
            finalReason = ''
            runDir = ''
            rawLog = ''
            escalated = $false
        }
        $record2 = [ordered]@{
            timestamp = '2026-01-01T10:01:00+08:00'
            event = 'run'
            taskKey = 'case17-key'
            title = 'case17-task-b'
            project = 'p'
            mode = 'workspace-write'
            provider = 'magpie'
            model = 'codex/gpt-6-luna'
            reasoningEffort = 'low'
            timeoutSec = 600
            exitCode = 1
            durationSec = 2.0
            inputTokens = 200
            outputTokens = 40
            cacheReadTokens = 0
            finalReason = ''
            runDir = ''
            rawLog = ''
            escalated = $true
        }

        $tmpLedger = Join-Path $env:TEMP ('dsh-ledger-' + [guid]::NewGuid().ToString('N') + '.jsonl')
        $tmpSummary = Join-Path $env:TEMP ('dsh-summary-' + [guid]::NewGuid().ToString('N') + '.md')
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $ledgerText = (($record1 | ConvertTo-Json -Compress -Depth 4) + [Environment]::NewLine +
            ($record2 | ConvertTo-Json -Compress -Depth 4) + [Environment]::NewLine)
        [System.IO.File]::WriteAllText($tmpLedger, $ledgerText, $utf8NoBom)

        $summaryArgs = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', $summaryPath,
            '-LedgerPath', $tmpLedger,
            '-OutFile', $tmpSummary
        )
        $summary = Invoke-PowerShellChild -ArgumentList $summaryArgs

        if ($summary.ExitCode -eq 0) {
            Write-Detail '[PASS] summarize-runs.ps1 返回 exit 0'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] summarize-runs.ps1 返回 exit ' + $summary.ExitCode + '（预期 0）')
        }

        if ([System.IO.File]::Exists($tmpSummary)) {
            $summaryText = [System.IO.File]::ReadAllText($tmpSummary, [System.Text.Encoding]::UTF8)
            $summaryText = $summaryText.TrimStart([char]0xFEFF)
            if ((Test-TextContains -Text $summaryText -Expected '二线升级留痕') -and
                (Test-TextContains -Text $summaryText -Expected '熔断状态预警')) {
                Write-Detail '[PASS] 报告生成且含二线升级留痕与熔断预警'
            } else {
                $allOk = $false
                Write-Detail '[FAIL] 报告缺少二线升级留痕或熔断预警'
            }
        } else {
            $allOk = $false
            Write-Detail '[FAIL] 汇总报告未生成'
        }

        if (-not $allOk) {
            foreach ($line in @(($batch.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('  [batch]   ' + $line.Trim())
            }
            foreach ($line in @(($summary.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('  [summary] ' + $line.Trim())
            }
        }

        $ok = $allOk
    } catch {
        Write-Detail ('[FAIL] 用例执行异常: ' + $_.Exception.Message)
        $ok = $false
    } finally {
        if ($null -ne $briefA) {
            Remove-TempBriefFile -Path $briefA
        }
        if ($null -ne $briefB) {
            Remove-TempBriefFile -Path $briefB
        }
        if ($null -ne $tmpLedger) {
            if ([System.IO.File]::Exists($tmpLedger)) {
                try {
                    [System.IO.File]::Delete($tmpLedger)
                } catch {
                }
            }
        }
        if ($null -ne $tmpSummary) {
            if ([System.IO.File]::Exists($tmpSummary)) {
                try {
                    [System.IO.File]::Delete($tmpSummary)
                } catch {
                }
            }
        }
        Write-Detail '[INFO] 临时产物已清理'
    }

    Write-CaseVerdict -Index 17 -Title $title -Ok $ok
}

# ---------------------------------------------------------------- Case 18

function Test-Case18 {
    $title = '新增门禁：只读写操作 / 合法 a..b.md / 章节倒序 / 空 -WorkDir 兜底'
    Write-CaseHeader -Index 18 -Title $title

    $validatorPath = Join-Path $repoRoot 'scripts\validate-brief.ps1'
    $repomapPath = Join-Path $repoRoot 'scripts\build-repomap.ps1'
    $summaryPath = Join-Path $repoRoot 'scripts\summarize-runs.ps1'

    $missingPaths = @()
    foreach ($requiredPath in @($validatorPath, $repomapPath, $summaryPath)) {
        if (-not [System.IO.File]::Exists($requiredPath)) {
            $missingPaths = $missingPaths + $requiredPath
        }
    }

    if ($missingPaths.Count -gt 0) {
        Write-Detail ('[FAIL] 脚本缺失: ' + ($missingPaths -join '、'))
        Write-CaseVerdict -Index 18 -Title $title -Ok $false
        return
    }

    # a) 只读模式：写操作动词紧邻文件名，同行后续出现「不得删除」也必须拦截。
    $readOnlyBrief = @'
# 任务目标

验证只读模式白名单中的写操作不会被同行的否定词掩盖。

# 允许改动文件白名单

- 修改 scripts\a.ps1（不得删除其他文件）

# 禁止触碰边界

- 严禁修改白名单之外的文件。

# 指定验收命令

Get-ChildItem scripts -File
'@

    # b-1) workspace-write：a..b.md 是合法文件名，不得被 .. 路径回溯规则误伤。
    $dottedNameBrief = @'
# 任务目标

验证白名单中的合法文件名 a..b.md 不被误判为路径回溯。

# 允许改动文件白名单

- a..b.md

# 禁止触碰边界

- 严禁修改白名单之外的文件。

# 指定验收命令

Get-ChildItem tests -File
'@

    # b-2) workspace-write：必填章节倒序必须拦截。
    $reversedBrief = @'
# 任务目标

验证必填章节倒序（禁止触碰边界先于允许改动文件白名单）会被拦截。

# 禁止触碰边界

- 严禁修改白名单之外的文件。

# 允许改动文件白名单

- a..b.md

# 指定验收命令

Get-ChildItem tests -File
'@

    $tempReadOnly = $null
    $tempDotted = $null
    $tempReversed = $null
    $ok = $false

    try {
        $tempReadOnly = New-TempBriefFile -Content $readOnlyBrief -Prefix 'dsh-brief-case18-readonly'
        $tempDotted = New-TempBriefFile -Content $dottedNameBrief -Prefix 'dsh-brief-case18-dotted'
        $tempReversed = New-TempBriefFile -Content $reversedBrief -Prefix 'dsh-brief-case18-reversed'

        $allOk = $true

        # a) 只读模式拦截写操作：exit 1。
        $readOnlyResult = Invoke-ValidatorChild -PromptPath $tempReadOnly -Mode 'read-only'
        if ($readOnlyResult.ExitCode -eq 1) {
            Write-Detail '[PASS] 只读模式拦截「- 修改 scripts\a.ps1（不得删除其他文件）」返回 exit 1'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 只读模式写操作拦截断言失败（exit=' + $readOnlyResult.ExitCode + '，预期 1）')
        }

        if (Test-TextContains -Text $readOnlyResult.Output -Expected '只读模式白名单不得声明写操作') {
            Write-Detail '[PASS] 输出指出只读模式白名单不得声明写操作'
        } else {
            $allOk = $false
            Write-Detail '[FAIL] 输出未命中只读模式写操作提示'
        }

        # b-1) 合法文件名 a..b.md 放行：exit 0。
        $dottedResult = Invoke-ValidatorChild -PromptPath $tempDotted -Mode 'workspace-write'
        if ($dottedResult.ExitCode -eq 0) {
            Write-Detail '[PASS] 合法文件名「- a..b.md」放行，返回 exit 0'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 合法文件名 a..b.md 被误拦（exit=' + $dottedResult.ExitCode + '，预期 0）')
        }

        # b-2) 章节倒序拦截：exit 1。
        $reversedResult = Invoke-ValidatorChild -PromptPath $tempReversed -Mode 'workspace-write'
        if ($reversedResult.ExitCode -eq 1) {
            Write-Detail '[PASS] 章节倒序返回 exit 1（预期拦截）'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 章节倒序拦截断言失败（exit=' + $reversedResult.ExitCode + '，预期 1）')
        }

        if (Test-TextContains -Text $reversedResult.Output -Expected '章节顺序错误') {
            Write-Detail '[PASS] 输出指出必填章节顺序错误'
        } else {
            $allOk = $false
            Write-Detail '[FAIL] 输出未命中章节顺序错误提示'
        }

        # c) 空 -WorkDir：两个脚本都必须 exit 1 且不抛未捕获异常。
        $emptyWorkDirCases = @(
            [pscustomobject]@{
                Name = "build-repomap.ps1 -WorkDir ''"
                Path = $repomapPath
            },
            [pscustomobject]@{
                Name = "summarize-runs.ps1 -WorkDir ''"
                Path = $summaryPath
            }
        )

        foreach ($emptyCase in $emptyWorkDirCases) {
            # PS 5.1 原生参数绑定会吞掉数组中的空字符串（子进程只收到 -WorkDir），
            # 这里改用 -Command 显式构造空串，确保被调脚本真正拿到 -WorkDir ''。
            $emptyCommand = "& '" + $emptyCase.Path + "' -WorkDir ''"
            $emptyArgs = @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass',
                '-Command', $emptyCommand
            )
            $emptyResult = Invoke-PowerShellChild -ArgumentList $emptyArgs

            if ($emptyResult.ExitCode -eq 1) {
                Write-Detail ('[PASS] ' + $emptyCase.Name + ' 返回 exit 1')
            } else {
                $allOk = $false
                Write-Detail ('[FAIL] ' + $emptyCase.Name + ' 返回 exit ' + $emptyResult.ExitCode + '（预期 1）')
            }

            if (Test-HasUnhandledException -Text $emptyResult.Output) {
                $allOk = $false
                Write-Detail ('[FAIL] ' + $emptyCase.Name + ' 抛出未捕获异常')
            } else {
                Write-Detail ('[PASS] ' + $emptyCase.Name + ' 无未捕获异常（优雅报错）')
            }
        }

        if (-not $allOk) {
            foreach ($line in @(($readOnlyResult.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('  [read-only] ' + $line.Trim())
            }
            foreach ($line in @(($dottedResult.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('  [a..b.md]   ' + $line.Trim())
            }
            foreach ($line in @(($reversedResult.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('  [reversed]  ' + $line.Trim())
            }
        }

        $ok = $allOk
    } catch {
        Write-Detail ('[FAIL] 用例执行异常: ' + $_.Exception.Message)
        $ok = $false
    } finally {
        Remove-TempBriefFile -Path $tempReadOnly
        Remove-TempBriefFile -Path $tempDotted
        Remove-TempBriefFile -Path $tempReversed
        Write-Detail '[INFO] 临时产物已清理'
    }

    Write-CaseVerdict -Index 18 -Title $title -Ok $ok
}

# ---------------------------------------------------------------- Case 19

function Test-Case19 {
    $title = '派发前网关面板锁定模型校验（本地 HttpListener 模拟 /v1/models）'
    Write-CaseHeader -Index 19 -Title $title

    $dispatchPath = Join-Path $repoRoot 'scripts\dispatch-dsh.ps1'
    if (-not [System.IO.File]::Exists($dispatchPath)) {
        Write-Detail ('[FAIL] 派发脚本不存在: ' + $dispatchPath)
        Write-CaseVerdict -Index 19 -Title $title -Ok $false
        return
    }

    $briefContent = @'
# 任务目标

验证派发前网关面板锁定模型校验会拦截未锁定模型、放行已锁定模型，并在网关不可达时降级放行。

# 允许改动文件白名单

无改动（只读侦察）。

# 禁止触碰边界

- 严禁修改 `README.md` 与 `docs/`。
- 严禁创建、删除或重命名任何文件。

# 指定验收命令

Get-ChildItem tests -File
'@

    # 本地临时 HttpListener：模拟 Magpie 面板 /v1/models 返回两条模型。
    $mockServerContent = @'
param(
    [int]$Port,
    [string]$ReadyFile
)

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add('http://127.0.0.1:' + $Port + '/')

try {
    $listener.Start()
} catch {
    exit 3
}

$body = '{"object":"list","data":[{"id":"auto/deepseek-v4.1-flash"},{"id":"codex/gpt-6-luna"}]}'
$payload = [System.Text.Encoding]::UTF8.GetBytes($body)
[System.IO.File]::WriteAllText($ReadyFile, 'ready')

$deadline = (Get-Date).AddSeconds(30)
$async = $null
while ((Get-Date) -lt $deadline) {
    if ($null -eq $async) {
        $async = $listener.BeginGetContext($null, $null)
    }

    if (-not $async.AsyncWaitHandle.WaitOne(200)) {
        continue
    }

    $context = $listener.EndGetContext($async)
    $async = $null

    try {
        $response = $context.Response
        $response.StatusCode = 200
        $response.ContentType = 'application/json; charset=utf-8'
        $response.ContentLength64 = $payload.Length
        $response.OutputStream.Write($payload, 0, $payload.Length)
        $response.OutputStream.Close()
        $response.Close()
    } catch {
        # 客户端提前断开时忽略，继续服务下一次请求。
    }
}

$listener.Stop()
'@

    # 桩看板脚本：被调用即落盘标记，用于证明拦截后未真正派发。
    $stubTemplate = @'
[CmdletBinding()]
param(
    [string]$PromptFile,
    [string]$Title,
    [string]$WorkDir,
    [string]$Mode,
    [string]$Project,
    [string]$Provider,
    [string]$Model,
    [string]$ReasoningEffort,
    [string]$TimeoutSec,
    [switch]$Escalated,
    [string]$TaskKey = '',
    [Parameter(ValueFromRemainingArguments = $true)][object[]]$ExtraArgs
)

[System.IO.File]::WriteAllText('__MARKER__', 'invoked')
exit 0
'@

    $tempBrief = $null
    $tmpOut = Join-Path $env:TEMP ('dsh-model-check-out-' + [guid]::NewGuid().ToString('N'))
    $mockServerPath = Join-Path $env:TEMP ('dsh-models-mock-' + [guid]::NewGuid().ToString('N') + '.ps1')
    $stubPath = Join-Path $env:TEMP ('dsh-model-check-stub-' + [guid]::NewGuid().ToString('N') + '.ps1')
    $readyFile = Join-Path $env:TEMP ('dsh-models-ready-' + [guid]::NewGuid().ToString('N') + '.txt')
    $markerFile = Join-Path $env:TEMP ('dsh-models-invoked-' + [guid]::NewGuid().ToString('N') + '.txt')
    $server = $null
    $blocked = $null
    $listenerReady = $false
    $ok = $false

    try {
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        [System.IO.File]::WriteAllText($mockServerPath, $mockServerContent, $utf8Bom)
        [System.IO.File]::WriteAllText($stubPath, $stubTemplate.Replace('__MARKER__', $markerFile), $utf8Bom)
        $tempBrief = New-TempBriefFile -Content $briefContent -Prefix 'dsh-brief-case19'

        # 取空闲端口后启动模拟面板，就绪标记落盘即视为可测；最多重试 3 次。
        $port = 0
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            $probe = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
            $probe.Start()
            $port = ([System.Net.IPEndPoint]$probe.LocalEndpoint).Port
            $probe.Stop()

            if ([System.IO.File]::Exists($readyFile)) {
                [System.IO.File]::Delete($readyFile)
            }

            $server = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass',
                '-File', $mockServerPath,
                '-Port', [string]$port,
                '-ReadyFile', $readyFile
            ) -PassThru -WindowStyle Hidden

            for ($i = 0; $i -lt 40; $i++) {
                if ([System.IO.File]::Exists($readyFile)) { break }
                Start-Sleep -Milliseconds 250
            }

            if ([System.IO.File]::Exists($readyFile)) {
                $listenerReady = $true
                break
            }

            if (($null -ne $server) -and (-not $server.HasExited)) {
                try { $server.Kill() } catch { }
            }
            $server = $null
        }

        if (-not $listenerReady) {
            Write-Detail '[FAIL] 本地模拟 /v1/models 的 HttpListener 启动失败（3 次重试均未就绪）'
            $ok = $false
            Write-CaseVerdict -Index 19 -Title $title -Ok $false
            return
        }

        $allOk = $true
        $modelCheckUrl = 'http://127.0.0.1:' + $port + '/v1/models'
        Write-Detail ('[INFO] 模拟面板地址: ' + $modelCheckUrl)

        # 1) 未锁定模型：派发前必须拦截并返回 exit 53，且桩脚本不得被执行。
        if ([System.IO.File]::Exists($markerFile)) {
            [System.IO.File]::Delete($markerFile)
        }

        $blockedArgs = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', $dispatchPath,
            '-PromptFile', $tempBrief,
            '-Title', 'case19-blocked',
            '-Model', 'workbuddy/deepseek-v4-pro',
            '-ModelCheckUrl', $modelCheckUrl,
            '-WatchScript', $stubPath,
            '-OutputRoot', $tmpOut
        )
        $blocked = Invoke-PowerShellChild -ArgumentList $blockedArgs

        if ($blocked.ExitCode -eq 53) {
            Write-Detail '[PASS] 未锁定模型 workbuddy/deepseek-v4-pro 被拦截（exit 53）'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 未锁定模型退出码 = ' + $blocked.ExitCode + '（预期 53）')
        }

        if (Test-TextContains -Text $blocked.Output -Expected '[FAIL] 模型不在面板锁定列表内: workbuddy/deepseek-v4-pro') {
            Write-Detail '[PASS] 输出命中「模型不在面板锁定列表内」拦截提示'
        } else {
            $allOk = $false
            Write-Detail '[FAIL] 输出未命中模型拦截提示'
        }

        if ((Test-TextContains -Text $blocked.Output -Expected 'auto/deepseek-v4.1-flash') -and
            (Test-TextContains -Text $blocked.Output -Expected 'codex/gpt-6-luna')) {
            Write-Detail '[PASS] 拦截提示包含当前可用模型清单'
        } else {
            $allOk = $false
            Write-Detail '[FAIL] 拦截提示未包含可用模型清单'
        }

        if ([System.IO.File]::Exists($markerFile)) {
            $allOk = $false
            Write-Detail '[FAIL] 拦截后桩脚本仍被执行（派发未被阻断）'
        } else {
            Write-Detail '[PASS] 拦截后桩脚本未被执行（派发已阻断）'
        }

        # 2) 已锁定模型：校验通过并正常派发（exit 0）。
        $allowedArgs = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', $dispatchPath,
            '-PromptFile', $tempBrief,
            '-Title', 'case19-allowed',
            '-Model', 'codex/gpt-6-luna',
            '-ModelCheckUrl', $modelCheckUrl,
            '-WatchScript', $stubPath,
            '-OutputRoot', $tmpOut,
            '-TaskKey', 'case19-allowed'
        )
        $allowed = Invoke-PowerShellChild -ArgumentList $allowedArgs

        if ($allowed.ExitCode -eq 0) {
            Write-Detail '[PASS] 已锁定模型 codex/gpt-6-luna 放行（exit 0）'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 已锁定模型退出码 = ' + $allowed.ExitCode + '（预期 0）')
        }

        if (Test-TextContains -Text $allowed.Output -Expected '[INFO] 面板锁定模型校验通过') {
            Write-Detail '[PASS] 输出包含面板锁定模型校验通过提示'
        } else {
            $allOk = $false
            Write-Detail '[FAIL] 输出未包含面板锁定模型校验通过提示'
        }

        # 3) 网关不可达：仅 [WARN] 降级放行，不阻断离线派发。
        $offlineArgs = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', $dispatchPath,
            '-PromptFile', $tempBrief,
            '-Title', 'case19-offline',
            '-Model', 'workbuddy/deepseek-v4-pro',
            '-ModelCheckUrl', 'http://127.0.0.1:1/v1/models',
            '-WatchScript', $stubPath,
            '-OutputRoot', $tmpOut,
            '-TaskKey', 'case19-offline'
        )
        $offline = Invoke-PowerShellChild -ArgumentList $offlineArgs

        if ($offline.ExitCode -eq 0) {
            Write-Detail '[PASS] 网关不可达时降级放行（exit 0）'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 网关不可达时退出码 = ' + $offline.ExitCode + '（预期 0）')
        }

        if (Test-TextContains -Text $offline.Output -Expected '[WARN] 网关模型面板不可达') {
            Write-Detail '[PASS] 网关不可达时输出 [WARN] 降级提示'
        } else {
            $allOk = $false
            Write-Detail '[FAIL] 网关不可达时未输出 [WARN] 降级提示'
        }

        if (-not $allOk) {
            foreach ($line in @(($blocked.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('  [blocked] ' + $line.Trim())
            }
            foreach ($line in @(($offline.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('  [offline] ' + $line.Trim())
            }
        }

        $ok = $allOk
    } catch {
        Write-Detail ('[FAIL] 用例执行异常: ' + $_.Exception.Message)
        $ok = $false
    } finally {
        if (($null -ne $server) -and (-not $server.HasExited)) {
            try { $server.Kill() } catch { }
        }
        Remove-TempBriefFile -Path $tempBrief
        foreach ($tempFile in @($mockServerPath, $stubPath, $readyFile, $markerFile)) {
            if ([System.IO.File]::Exists($tempFile)) {
                try { [System.IO.File]::Delete($tempFile) } catch { }
            }
        }
        if ([System.IO.Directory]::Exists($tmpOut)) {
            try {
                [System.IO.Directory]::Delete($tmpOut, $true)
            } catch {
                Write-Detail ('[WARN] 临时输出目录清理失败: ' + $_.Exception.Message)
            }
        }
        Write-Detail '[INFO] 临时模拟面板、桩脚本与输出目录已清理'
    }

    Write-CaseVerdict -Index 19 -Title $title -Ok $ok
}

# ---------------------------------------------------------------- Case 20

function Test-Case20 {
    $title = '通道自动回退（主模型 exit 124 后切换备选模型并成功）'
    Write-CaseHeader -Index 20 -Title $title

    $dispatchPath = Join-Path $repoRoot 'scripts\dispatch-dsh.ps1'
    if (-not [System.IO.File]::Exists($dispatchPath)) {
        Write-Detail ('[FAIL] 派发脚本不存在: ' + $dispatchPath)
        Write-CaseVerdict -Index 20 -Title $title -Ok $false
        return
    }

    $briefContent = @'
# 任务目标

验证通道自动回退：主模型返回 exit 124 时自动切换备选通道并成功派发。

# 允许改动文件白名单

无改动（只读侦察）。

# 禁止触碰边界

- 严禁修改 `README.md` 与 `docs/`。
- 严禁创建、删除或重命名任何文件。

# 指定验收命令

Get-ChildItem tests -File
'@

    # 回退桩：主模型返回 124，备选模型返回 0，并逐次记录收到的模型名。
    $stubContent = @'
[CmdletBinding()]
param(
    [string]$PromptFile,
    [string]$Title,
    [string]$WorkDir,
    [string]$Mode,
    [string]$Project,
    [string]$Provider,
    [string]$Model,
    [string]$ReasoningEffort,
    [string]$TimeoutSec,
    [switch]$Escalated,
    [string]$TaskKey = '',
    [Parameter(ValueFromRemainingArguments = $true)][object[]]$ExtraArgs
)

Add-Content -Path '__MODEL_LOG__' -Value $Model -Encoding UTF8

if ($Model -eq 'auto/deepseek-v4.1-flash') {
    Write-Output '[STUB] primary channel simulated silence timeout'
    exit 124
}

if ($Model -eq 'ai-feiyuapi/deepseek-v4.1-flash') {
    Write-Output '[STUB] fallback channel success'
    exit 0
}

Write-Output ('[STUB] unexpected model: ' + $Model)
exit 9
'@

    $tempBrief = $null
    $stubPath = $null
    $tmpOut = Join-Path $env:TEMP ('dsh-fallback-out-' + [guid]::NewGuid().ToString('N'))
    $modelLog = Join-Path $env:TEMP ('dsh-fallback-models-' + [guid]::NewGuid().ToString('N') + '.log')
    $ok = $false

    try {
        [void][System.IO.Directory]::CreateDirectory($tmpOut)
        $tempBrief = New-TempBriefFile -Content $briefContent -Prefix 'dsh-brief-fallback'
        $stubPath = Join-Path $env:TEMP ('dsh-fallback-stub-' + [guid]::NewGuid().ToString('N') + '.ps1')
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        [System.IO.File]::WriteAllText($stubPath, $stubContent.Replace('__MODEL_LOG__', $modelLog), $utf8Bom)

        $dispatchArgs = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', $dispatchPath,
            '-PromptFile', $tempBrief,
            '-Title', 'case20-fallback',
            '-WatchScript', $stubPath,
            '-OutputRoot', $tmpOut,
            '-SkipModelCheck'
        )
        $result = Invoke-PowerShellChild -ArgumentList $dispatchArgs

        $allOk = $true

        if ($result.ExitCode -eq 0) {
            Write-Detail '[PASS] 自动回退后最终 exit 0'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 最终退出码 = ' + $result.ExitCode + '（预期 0）')
        }

        $expectedWarn = '[WARN] 通道 auto/deepseek-v4.1-flash 返回 exit 124，自动回退至备选通道: ai-feiyuapi/deepseek-v4.1-flash'
        if (Test-TextContains -Text $result.Output -Expected $expectedWarn) {
            Write-Detail '[PASS] 输出包含自动回退 [WARN] 日志'
        } else {
            $allOk = $false
            Write-Detail '[FAIL] 输出未包含自动回退 [WARN] 日志'
        }

        # 桩脚本应恰好被调用两次：主模型一次、备选模型一次。
        $models = @()
        if ([System.IO.File]::Exists($modelLog)) {
            foreach ($modelLine in [System.IO.File]::ReadAllLines($modelLog, [System.Text.Encoding]::UTF8)) {
                $cleanModel = $modelLine.Trim().TrimStart([char]0xFEFF)
                if ($cleanModel.Length -gt 0) {
                    $models += $cleanModel
                }
            }
        }

        if (($models.Count -eq 2) -and
            ($models[0] -eq 'auto/deepseek-v4.1-flash') -and
            ($models[1] -eq 'ai-feiyuapi/deepseek-v4.1-flash')) {
            Write-Detail '[PASS] 回退重跑仅尝试一次：主模型 -> 备选模型'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 模型调用序列异常: ' + ($models -join ' -> ') + '（预期 auto/deepseek-v4.1-flash -> ai-feiyuapi/deepseek-v4.1-flash）')
        }

        # 账本须记录实际生效模型与回退标记。
        $ledgerPath = Join-Path $tmpOut 'runs.jsonl'
        $runEntry = $null
        if ([System.IO.File]::Exists($ledgerPath)) {
            foreach ($ledgerLine in [System.IO.File]::ReadAllLines($ledgerPath, [System.Text.Encoding]::UTF8)) {
                $trimmedLine = $ledgerLine.Trim()
                if ($trimmedLine.Length -eq 0) {
                    continue
                }
                $entry = $null
                try {
                    $entry = $trimmedLine | ConvertFrom-Json
                } catch {
                    $entry = $null
                }
                if ($null -eq $entry) {
                    continue
                }
                $eventProperty = $entry.PSObject.Properties['event']
                if (($null -ne $eventProperty) -and (([string]$eventProperty.Value) -eq 'run')) {
                    $runEntry = $entry
                }
            }
        }

        $ledgerModel = ''
        $ledgerFallback = $false
        $ledgerFallbackFrom = ''
        if ($null -ne $runEntry) {
            $modelProperty = $runEntry.PSObject.Properties['model']
            if ($null -ne $modelProperty) {
                $ledgerModel = [string]$modelProperty.Value
            }
            $fallbackProperty = $runEntry.PSObject.Properties['fallback']
            if ($null -ne $fallbackProperty) {
                $ledgerFallback = [bool]$fallbackProperty.Value
            }
            $fallbackFromProperty = $runEntry.PSObject.Properties['fallbackFrom']
            if ($null -ne $fallbackFromProperty) {
                $ledgerFallbackFrom = [string]$fallbackFromProperty.Value
            }
        }

        if (($ledgerModel -eq 'ai-feiyuapi/deepseek-v4.1-flash') -and
            ($ledgerFallback -eq $true) -and
            ($ledgerFallbackFrom -eq 'auto/deepseek-v4.1-flash')) {
            Write-Detail '[PASS] 账本记录实际生效模型与回退标记'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 账本回退留痕异常（model=' + $ledgerModel + ' fallback=' + $ledgerFallback + ' fallbackFrom=' + $ledgerFallbackFrom + '）')
        }

        if (-not $allOk) {
            foreach ($line in @(($result.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('  [dispatch] ' + $line.Trim())
            }
        }

        $ok = $allOk
    } catch {
        Write-Detail ('[FAIL] 用例执行异常: ' + $_.Exception.Message)
        $ok = $false
    } finally {
        Remove-TempBriefFile -Path $tempBrief
        Remove-TempBriefFile -Path $stubPath
        if ([System.IO.File]::Exists($modelLog)) {
            try { [System.IO.File]::Delete($modelLog) } catch { }
        }
        if ([System.IO.Directory]::Exists($tmpOut)) {
            try {
                [System.IO.Directory]::Delete($tmpOut, $true)
            } catch {
                Write-Detail ('[WARN] 临时输出目录清理失败: ' + $_.Exception.Message)
            }
        }
        Write-Detail '[INFO] 临时任务书、回退桩与输出目录已清理'
    }

    Write-CaseVerdict -Index 20 -Title $title -Ok $ok
}

# ---------------------------------------------------------------- Case 21

function Test-Case21 {
    $title = '插件打包安装与外部跨项目调用（产物 / 编码 / 任务书）'
    Write-CaseHeader -Index 21 -Title $title

    $installerPath = Join-Path $repoRoot 'scripts\install-plugin.ps1'
    if (-not [System.IO.File]::Exists($installerPath)) {
        Write-Detail ('[FAIL] 安装脚本不存在: ' + $installerPath)
        Write-CaseVerdict -Index 21 -Title $title -Ok $false
        return
    }

    $tempRoot = Join-Path $env:TEMP ('dsh-plugin-install-' + [guid]::NewGuid().ToString('N'))
    $targetDir = Join-Path $tempRoot 'dsh-workbench'
    $businessDir = Join-Path $tempRoot 'external-business'
    $pushed = $false
    $ok = $false

    try {
        [void][System.IO.Directory]::CreateDirectory($businessDir)
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText((Join-Path $businessDir '.dsh-project'), '外部业务项目', $utf8NoBom)

        Write-Detail ('[INFO] 临时安装目录: ' + $targetDir)
        Write-Detail ('[INFO] 模拟外部业务目录: ' + $businessDir)

        $installArgs = @(
            '-NoProfile',
            '-ExecutionPolicy', 'Bypass',
            '-File', $installerPath,
            '-TargetDir', $targetDir
        )
        $installResult = Invoke-PowerShellChild -ArgumentList $installArgs

        if ($installResult.ExitCode -ne 0) {
            Write-Detail ('[FAIL] install-plugin.ps1 返回 exit ' + $installResult.ExitCode + '（预期 0）')
            foreach ($line in @(($installResult.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('  [install] ' + $line.Trim())
            }
            Write-CaseVerdict -Index 21 -Title $title -Ok $false
            return
        }

        Write-Detail '[PASS] install-plugin.ps1 返回 exit 0'
        $allOk = $true

        # 1) 安装产物齐全：插件清单、规则、技能、脚本与模板。
        $requiredArtifacts = @(
            'plugin.json',
            'mcp_config.json',
            'mcp\server.mjs',
            'mcp\app.html',
            'README.md',
            'rules\AGENTS.md',
            'skills\dsh-workbench\SKILL.md',
            'skills\dsh-workbench\scripts\new-brief.ps1',
            'skills\dsh-workbench\scripts\validate-brief.ps1',
            'skills\dsh-workbench\scripts\build-repomap.ps1',
            'skills\dsh-workbench\scripts\dispatch-dsh.ps1',
            'skills\dsh-workbench\scripts\verify-delivery.ps1',
            'skills\dsh-workbench\templates\task-brief.template.md',
            'skills\dsh-workbench\templates\scout-brief.template.md'
        )

        $missingArtifacts = New-Object 'System.Collections.Generic.List[string]'
        foreach ($relPath in $requiredArtifacts) {
            $fullPath = Join-Path $targetDir $relPath
            if (-not [System.IO.File]::Exists($fullPath)) {
                $missingArtifacts.Add($relPath)
            }
        }

        if ($missingArtifacts.Count -eq 0) {
            Write-Detail ('[PASS] 安装产物齐全（核对 ' + $requiredArtifacts.Count + ' 个关键文件）')
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 缺少安装产物: ' + ($missingArtifacts -join ', '))
        }

        # 2) 脚本同步完整，且安装脚本自身不得被复制进技能脚本目录。
        $expectedScripts = @(
            Get-ChildItem -LiteralPath (Join-Path $repoRoot 'scripts') -Filter '*.ps1' -File |
                Where-Object { $_.Name -ne 'install-plugin.ps1' }
        )
        $installedScripts = @(
            Get-ChildItem -LiteralPath (Join-Path $targetDir 'skills\dsh-workbench\scripts') -Filter '*.ps1' -File
        )

        $missingScripts = New-Object 'System.Collections.Generic.List[string]'
        foreach ($scriptFile in $expectedScripts) {
            $installedPath = Join-Path (Join-Path $targetDir 'skills\dsh-workbench\scripts') $scriptFile.Name
            if (-not [System.IO.File]::Exists($installedPath)) {
                $missingScripts.Add($scriptFile.Name)
            }
        }

        $selfInstalled = [System.IO.File]::Exists((Join-Path $targetDir 'skills\dsh-workbench\scripts\install-plugin.ps1'))
        if (($missingScripts.Count -eq 0) -and ($installedScripts.Count -eq $expectedScripts.Count) -and (-not $selfInstalled)) {
            Write-Detail ('[PASS] 脚本同步完整（' + $installedScripts.Count + ' 个，已排除 install-plugin.ps1）')
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] 脚本同步异常（缺少: ' + ($missingScripts -join ', ') + '；实际 ' + $installedScripts.Count + ' 个；安装脚本被复制: ' + $selfInstalled + '）')
        }

        # 3) plugin.json：无 BOM、可解析、字段严格白名单。
        $jsonPath = Join-Path $targetDir 'plugin.json'
        $jsonCheck = Test-Utf8NoBomFile -Path $jsonPath
        $jsonOk = $false

        if (-not $jsonCheck.Ok) {
            Write-Detail ('[FAIL] plugin.json 编码不合规: ' + $jsonCheck.Reason)
        } else {
            try {
                $jsonText = [System.IO.File]::ReadAllText($jsonPath, [System.Text.Encoding]::UTF8)
                $jsonMeta = $jsonText | ConvertFrom-Json

                $allowedFields = @('name', 'displayName', 'version', 'description', 'author', 'suggestedPrompts')
                $actualFields = @($jsonMeta.PSObject.Properties | ForEach-Object { $_.Name })
                $extraFields = @($actualFields | Where-Object { $allowedFields -notcontains $_ })
                $missingFields = @($allowedFields | Where-Object { $actualFields -notcontains $_ })
                $prompts = @($jsonMeta.suggestedPrompts)
                $promptsOk = ($prompts.Count -eq 3)
                foreach ($prompt in $prompts) {
                    if ([string]::IsNullOrWhiteSpace([string]$prompt) -or (([string]$prompt) -notmatch '[\u4e00-\u9fa5]')) {
                        $promptsOk = $false
                    }
                }

                $jsonOk = (($jsonMeta.name -eq 'dsh-workbench') -and
                    ($jsonMeta.displayName -eq '反重力指挥 DSH 工作台') -and
                    ($jsonMeta.version -eq '1.0.0') -and
                    ($jsonMeta.author -eq 'local') -and
                    ($extraFields.Count -eq 0) -and
                    ($missingFields.Count -eq 0) -and
                    $promptsOk)

                if ($jsonOk) {
                    Write-Detail '[PASS] plugin.json 可解析、字段白名单合规、suggestedPrompts 为 3 条中文指令'
                } else {
                    Write-Detail ('[FAIL] plugin.json 字段异常（多余: ' + ($extraFields -join ', ') + '；缺少: ' + ($missingFields -join ', ') + '；prompts=' + $prompts.Count + '）')
                }
            } catch {
                Write-Detail ('[FAIL] plugin.json 解析失败: ' + $_.Exception.Message)
            }
        }

        if (-not $jsonOk) {
            $allOk = $false
        }

        # 4) rules/AGENTS.md：≤10 行、无 frontmatter、指向技能与业务锚点。
        $agentsPath = Join-Path $targetDir 'rules\AGENTS.md'
        $agentsOk = $false
        if ([System.IO.File]::Exists($agentsPath)) {
            $agentsLines = @([System.IO.File]::ReadAllLines($agentsPath, [System.Text.Encoding]::UTF8))
            $agentsText = ($agentsLines -join "`n")
            $noFrontMatter = ($agentsLines.Count -eq 0) -or ($agentsLines[0].Trim() -ne '---')
            $agentsOk = (($agentsLines.Count -le 10) -and $noFrontMatter -and
                (Test-TextContains -Text $agentsText -Expected 'dsh-workbench') -and
                (Test-TextContains -Text $agentsText -Expected '.dsh-project'))

            if ($agentsOk) {
                Write-Detail ('[PASS] rules/AGENTS.md 精简合规（' + $agentsLines.Count + ' 行、无 frontmatter）')
            } else {
                Write-Detail ('[FAIL] rules/AGENTS.md 不合规（行数=' + $agentsLines.Count + '，无 frontmatter=' + $noFrontMatter + '）')
            }
        } else {
            Write-Detail '[FAIL] rules/AGENTS.md 不存在'
        }

        if (-not $agentsOk) {
            $allOk = $false
        }

        # 5) SKILL.md：YAML frontmatter、插件脚本路径、5 步工作流、模型分层、exit 126 与 BOM 红线。
        $skillPath = Join-Path $targetDir 'skills\dsh-workbench\SKILL.md'
        $skillOk = $false
        if ([System.IO.File]::Exists($skillPath)) {
            $skillText = [System.IO.File]::ReadAllText($skillPath, [System.Text.Encoding]::UTF8)
            $skillLines = @($skillText -split '\r\n|\n|\r')
            $frontEnd = -1
            if (($skillLines.Count -gt 1) -and ($skillLines[0].Trim() -eq '---')) {
                for ($i = 1; $i -lt $skillLines.Count; $i++) {
                    if ($skillLines[$i].Trim() -eq '---') {
                        $frontEnd = $i
                        break
                    }
                }
            }

            $frontMatter = ''
            if ($frontEnd -gt 0) {
                $frontMatter = @($skillLines[1..($frontEnd - 1)]) -join "`n"
            }

            $frontMatterOk = ($frontMatter -match '(?m)^name:\s*dsh-workbench\s*$') -and
                ($frontMatter -match '(?m)^description:\s*\S')

            $bodyOk = $skillText.Contains('$HOME/.gemini/config/plugins/dsh-workbench/skills/dsh-workbench/scripts/') -and
                $skillText.Contains('auto/deepseek-v4.1-flash') -and
                $skillText.Contains('workbuddy/hy4flash-free') -and
                $skillText.Contains('codex/gpt-6-luna') -and
                $skillText.Contains('exit 126') -and
                $skillText.Contains('BOM')

            $skillOk = ($frontMatterOk -and $bodyOk)

            if ($skillOk) {
                Write-Detail '[PASS] SKILL.md frontmatter、脚本路径、模型分层、exit 126 与 BOM 红线齐全'
            } else {
                Write-Detail ('[FAIL] SKILL.md 内容不完整（frontmatter=' + $frontMatterOk + '，正文关键项=' + $bodyOk + '）')
            }
        } else {
            Write-Detail '[FAIL] skills/dsh-workbench/SKILL.md 不存在'
        }

        if (-not $skillOk) {
            $allOk = $false
        }

        # 6) 全部 .md 无 BOM；全部 .ps1 有 BOM 且通过 PS 5.1 语法解析。
        $mdFiles = @(Get-ChildItem -LiteralPath $targetDir -Recurse -Filter '*.md' -File)
        $badMd = New-Object 'System.Collections.Generic.List[string]'
        foreach ($mdFile in $mdFiles) {
            $mdCheck = Test-Utf8NoBomFile -Path $mdFile.FullName
            if (-not $mdCheck.Ok) {
                $badMd.Add($mdFile.FullName + ' (' + $mdCheck.Reason + ')')
            }
        }

        if (($mdFiles.Count -gt 0) -and ($badMd.Count -eq 0)) {
            Write-Detail ('[PASS] 安装目录全部 .md 为 UTF-8 无 BOM（' + $mdFiles.Count + ' 个）')
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] .md 编码不合规: ' + ($badMd -join '; '))
        }

        $psFiles = @(Get-ChildItem -LiteralPath $targetDir -Recurse -Filter '*.ps1' -File)
        $badPs = New-Object 'System.Collections.Generic.List[string]'
        foreach ($psFile in $psFiles) {
            $bomOk = $false
            try {
                $bytes = [System.IO.File]::ReadAllBytes($psFile.FullName)
                $bomOk = (($bytes.Length -ge 3) -and ($bytes[0] -eq 0xEF) -and ($bytes[1] -eq 0xBB) -and ($bytes[2] -eq 0xBF))
            } catch {
                $bomOk = $false
            }

            $parseOk = $false
            if ($bomOk) {
                try {
                    $tokens = $null
                    $parseErrors = $null
                    [void][System.Management.Automation.Language.Parser]::ParseFile(
                        $psFile.FullName,
                        [ref]$tokens,
                        [ref]$parseErrors
                    )
                    if (($null -eq $parseErrors) -or (@($parseErrors).Count -eq 0)) {
                        $parseOk = $true
                    }
                } catch {
                    $parseOk = $false
                }
            }

            if (-not ($bomOk -and $parseOk)) {
                $badPs.Add($psFile.Name + ' (BOM=' + $bomOk + ', Parse=' + $parseOk + ')')
            }
        }

        if (($psFiles.Count -gt 0) -and ($badPs.Count -eq 0)) {
            Write-Detail ('[PASS] 安装目录全部 .ps1 带 BOM 且语法解析通过（' + $psFiles.Count + ' 个）')
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] .ps1 编码或语法不合规: ' + ($badPs -join '; '))
        }

        # 7) MCP App 面板：配置、服务端与页面同步安装且无 BOM；存在 node 时走 stdio JSON-RPC 冒烟。
        $mcpConfigPath = Join-Path $targetDir 'mcp_config.json'
        $mcpServerPath = Join-Path $targetDir 'mcp\server.mjs'
        $mcpAppPath = Join-Path $targetDir 'mcp\app.html'
        $mcpOk = $true

        foreach ($mcpFile in @($mcpConfigPath, $mcpServerPath, $mcpAppPath)) {
            if (-not [System.IO.File]::Exists($mcpFile)) {
                $mcpOk = $false
                Write-Detail ('[FAIL] 缺少 MCP App 文件: ' + $mcpFile)
            }
        }

        if ($mcpOk) {
            $badMcpEncoding = New-Object 'System.Collections.Generic.List[string]'
            foreach ($mcpFile in @($mcpConfigPath, $mcpServerPath, $mcpAppPath)) {
                $mcpCheck = Test-Utf8NoBomFile -Path $mcpFile
                if (-not $mcpCheck.Ok) {
                    $badMcpEncoding.Add($mcpFile + ' (' + $mcpCheck.Reason + ')')
                }
            }

            if ($badMcpEncoding.Count -eq 0) {
                Write-Detail '[PASS] mcp_config.json、mcp/server.mjs 与 mcp/app.html 已同步安装且为 UTF-8 无 BOM'
            } else {
                $mcpOk = $false
                Write-Detail ('[FAIL] MCP App 文件编码不合规: ' + ($badMcpEncoding -join '; '))
            }
        }

        if ($mcpOk) {
            try {
                $mcpConfigText = [System.IO.File]::ReadAllText($mcpConfigPath, [System.Text.Encoding]::UTF8)
                $mcpConfig = $mcpConfigText | ConvertFrom-Json
                if (($null -eq $mcpConfig.mcpServers) -or
                    ($null -eq $mcpConfig.mcpServers.PSObject.Properties['dsh-workbench'])) {
                    $mcpOk = $false
                    Write-Detail '[FAIL] mcp_config.json 缺少 dsh-workbench 服务配置'
                }
            } catch {
                $mcpOk = $false
                Write-Detail ('[FAIL] mcp_config.json 解析失败: ' + $_.Exception.Message)
            }
        }

        $nodeCommand = Get-Command node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($mcpOk -and ($null -ne $nodeCommand)) {
            $mcpSmokeOk = $false
            $mcpSmokeDetail = ''
            $mcpStderrPath = Join-Path $tempRoot 'mcp-node-stderr.log'
            try {
                $initRequest = @{
                    jsonrpc = '2.0'
                    id      = 1
                    method  = 'initialize'
                    params  = @{
                        protocolVersion = '2025-06-18'
                        capabilities    = @{}
                        clientInfo      = @{ name = 'verify-workflow'; version = '1.0.0' }
                    }
                } | ConvertTo-Json -Depth 8 -Compress
                $readRequest = @{
                    jsonrpc = '2.0'
                    id      = 2
                    method  = 'resources/read'
                    params  = @{ uri = 'ui://dsh-workbench/app.html' }
                } | ConvertTo-Json -Depth 8 -Compress

                $nodePath = [string]$nodeCommand.Source
                # 原生命令写 stderr 时，PS 5.1 在 Stop 策略下会抛 NativeCommandError；临时降级以便读取协议响应。
                $previousNodeEap = $ErrorActionPreference
                $ErrorActionPreference = 'Continue'
                try {
                    $mcpOutput = @(@($initRequest, $readRequest) | & $nodePath $mcpServerPath 2> $mcpStderrPath)
                    $mcpExitCode = $LASTEXITCODE
                } finally {
                    $ErrorActionPreference = $previousNodeEap
                }

                $mcpResponses = @()
                foreach ($line in $mcpOutput) {
                    $text = ([string]$line).Trim()
                    if (($text.Length -gt 0) -and ($text.StartsWith('{'))) {
                        try {
                            $mcpResponses += ($text | ConvertFrom-Json)
                        } catch {
                            # 非 JSON 行（如诊断信息）忽略。
                        }
                    }
                }

                $initResponse = @($mcpResponses | Where-Object { ($_.jsonrpc -eq '2.0') -and ($_.id -eq 1) }) | Select-Object -First 1
                $readResponse = @($mcpResponses | Where-Object { ($_.jsonrpc -eq '2.0') -and ($_.id -eq 2) }) | Select-Object -First 1

                $appContent = $null
                if ($null -ne $readResponse) {
                    $contents = @($readResponse.result.contents)
                    if ($contents.Count -gt 0) {
                        $appContent = $contents[0]
                    }
                }

                $mcpSmokeOk = ($null -ne $initResponse) -and
                    ($null -eq $initResponse.error) -and
                    ($null -ne $initResponse.result.serverInfo) -and
                    ($initResponse.result.serverInfo.name -eq 'dsh-workbench') -and
                    ($null -ne $readResponse) -and
                    ($null -eq $readResponse.error) -and
                    ($null -ne $appContent) -and
                    ($appContent.mimeType -eq 'text/html;profile=mcp-app') -and
                    (-not [string]::IsNullOrWhiteSpace([string]$appContent.text))

                if (-not $mcpSmokeOk) {
                    $mcpSmokeDetail = 'exit=' + $mcpExitCode + '，JSON-RPC 响应数=' + @($mcpResponses).Count
                }
            } catch {
                $mcpSmokeDetail = '异常: ' + $_.Exception.Message
            }

            if ($mcpSmokeOk) {
                Write-Detail '[PASS] mcp/server.mjs stdio 冒烟通过（initialize + resources/read 返回 text/html;profile=mcp-app）'
            } else {
                $mcpOk = $false
                if ([System.IO.File]::Exists($mcpStderrPath)) {
                    $stderrText = ([System.IO.File]::ReadAllText($mcpStderrPath)).Trim()
                    if ($stderrText.Length -gt 0) {
                        $mcpSmokeDetail = $mcpSmokeDetail + '；stderr: ' + $stderrText
                    }
                }
                Write-Detail ('[FAIL] MCP App stdio 冒烟失败: ' + $mcpSmokeDetail)
            }
        } elseif ($mcpOk) {
            Write-Detail '[INFO] 未检测到 node 命令，跳过 MCP App stdio 冒烟'
        }

        if (-not $mcpOk) {
            $allOk = $false
        }

        # 8) 外部业务目录调用插件内 new-brief.ps1：任务书落到业务目录且能读取插件模板。
        $pluginNewBrief = Join-Path $targetDir 'skills\dsh-workbench\scripts\new-brief.ps1'
        Push-Location -LiteralPath $businessDir
        $pushed = $true
        $briefArgs = @(
            '-NoProfile',
            '-ExecutionPolicy', 'Bypass',
            '-File', $pluginNewBrief,
            '-Type', 'task',
            '-Name', '外部验收',
            '-Goal', '验证插件模板与业务目录落盘'
        )
        $briefResult = Invoke-PowerShellChild -ArgumentList $briefArgs
        Pop-Location
        $pushed = $false

        $briefOk = $false
        if ($briefResult.ExitCode -eq 0) {
            $briefDir = Join-Path $businessDir 'input\briefs'
            $generated = @()
            if ([System.IO.Directory]::Exists($briefDir)) {
                $generated = @(Get-ChildItem -LiteralPath $briefDir -Filter '*-外部验收.md' -File)
            }

            if ($generated.Count -eq 1) {
                $briefText = [System.IO.File]::ReadAllText($generated[0].FullName, [System.Text.Encoding]::UTF8)
                $briefText = $briefText.TrimStart([char]0xFEFF)
                $briefEncoding = Test-Utf8NoBomFile -Path $generated[0].FullName
                $sectionsOk = $true
                foreach ($section in @('# 任务目标', '# 允许改动文件白名单', '# 禁止触碰边界', '# 指定验收命令')) {
                    if (-not (Test-TextContains -Text $briefText -Expected $section)) {
                        $sectionsOk = $false
                    }
                }

                $briefOk = ($briefEncoding.Ok -and
                    (Test-TextContains -Text $briefText -Expected '验证插件模板与业务目录落盘') -and
                    (Test-TextContains -Text $briefText -Expected '<!-- 用法：整份复制为新任务书') -and
                    $sectionsOk)

                if ($briefOk) {
                    Write-Detail ('[PASS] 外部业务目录生成任务书并读取插件模板: ' + $generated[0].Name)
                } else {
                    Write-Detail ('[FAIL] 任务书内容或编码异常（模板标记/章节/Goal/无 BOM=' + $briefOk + '）')
                }
            } else {
                Write-Detail ('[FAIL] 业务目录未生成唯一任务书（实际 ' + $generated.Count + ' 个，目录: ' + $briefDir + '）')
            }
        } else {
            Write-Detail ('[FAIL] 插件内 new-brief.ps1 返回 exit ' + $briefResult.ExitCode + '（预期 0）')
        }

        if (-not $briefOk) {
            $allOk = $false
            foreach ($line in @(($briefResult.Output -split '\r\n|\n|\r') | Where-Object { $_.Trim().Length -gt 0 })) {
                Write-Detail ('  [new-brief] ' + $line.Trim())
            }
        }

        # 9) -Clean 移除旧产物后仍能完整重装。
        $stalePath = Join-Path $targetDir 'stale-from-old-install.txt'
        [System.IO.File]::WriteAllText($stalePath, 'stale', $utf8NoBom)
        $cleanArgs = @(
            '-NoProfile',
            '-ExecutionPolicy', 'Bypass',
            '-File', $installerPath,
            '-TargetDir', $targetDir,
            '-Clean'
        )
        $cleanResult = Invoke-PowerShellChild -ArgumentList $cleanArgs
        $cleanSkillPath = Join-Path $targetDir 'skills\dsh-workbench\SKILL.md'

        if (($cleanResult.ExitCode -eq 0) -and (-not [System.IO.File]::Exists($stalePath)) -and [System.IO.File]::Exists($cleanSkillPath)) {
            Write-Detail '[PASS] -Clean 清理旧产物后完整重装（exit 0）'
        } else {
            $allOk = $false
            Write-Detail ('[FAIL] -Clean 重装异常（exit=' + $cleanResult.ExitCode + '，旧产物仍存在=' + [System.IO.File]::Exists($stalePath) + '）')
        }

        $ok = $allOk
    } catch {
        Write-Detail ('[FAIL] 用例执行异常: ' + $_.Exception.Message)
        $ok = $false
    } finally {
        if ($pushed) {
            Pop-Location
        }

        if ([System.IO.Directory]::Exists($tempRoot)) {
            try {
                [System.IO.Directory]::Delete($tempRoot, $true)
                Write-Detail ('[INFO] 临时安装与业务目录已清理: ' + $tempRoot)
            } catch {
                Write-Detail ('[WARN] 临时目录清理失败: ' + $_.Exception.Message)
            }
        }
    }

    Write-CaseVerdict -Index 21 -Title $title -Ok $ok
}

# ---------------------------------------------------------------- 主流程

Write-Output '============================================================'
Write-Output ' 反重力指挥 DSH 规范工作台 · 工作流自动化校验'
Write-Output (' 仓库根目录: ' + $repoRoot)
Write-Output (' 当前 PS 版本: ' + $PSVersionTable.PSVersion.ToString())
Write-Output '============================================================'

Push-Location $repoRoot
try {
    Test-Case1
    Test-Case2
    Test-Case3
    Test-Case4
    Test-Case5
    Test-Case6
    Test-Case7
    Test-Case8
    Test-Case9
    Test-Case10
    Test-Case11
    Test-Case12
    Test-Case13
    Test-Case14
    Test-Case15
    Test-Case16
    Test-Case17
    Test-Case18
    Test-Case19
    Test-Case20
    Test-Case21
} catch {
    Write-Output ''
    Write-Output ('[ERROR] 主流程异常: ' + $_.Exception.Message)
    $script:CaseFailed = $script:CaseFailed + 1
} finally {
    Pop-Location
}

Write-Output ''
Write-Output ('[SUMMARY] ' + $script:CasePassed + '/' + $script:CaseTotal + ' passed')

if (($script:CaseFailed -eq 0) -and ($script:CasePassed -eq $script:CaseTotal)) {
    exit 0
}

exit 1
