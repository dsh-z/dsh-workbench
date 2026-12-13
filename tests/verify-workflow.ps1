# verify-workflow.ps1
# 反重力指挥 DSH 规范工作台 · 自动化校验（Windows PowerShell 5.1 兼容）
# 本文件必须保存为 UTF-8 with BOM，否则 PS 5.1 会把中文注释解析成乱码并报语法错误。
#
# 覆盖 11 项断言：
#   Case 1  scripts/*.ps1 与 tests/*.ps1 均为 UTF-8 BOM 且可被 PS 5.1 解析器解析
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
#
# 用法：
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\verify-workflow.ps1
# 全部通过 exit 0；任一失败 exit 1。

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$script:CaseTotal = 11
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
    Write-CaseHeader -Index 1 -Title '脚本编码（UTF-8 BOM）与 PS 5.1 语法解析'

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
        Write-CaseVerdict -Index 1 -Title '脚本编码（UTF-8 BOM）与 PS 5.1 语法解析' -Ok $false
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

    Write-Detail ('共检查 ' + $files.Count + ' 个 .ps1 文件')
    Write-CaseVerdict -Index 1 -Title '脚本编码（UTF-8 BOM）与 PS 5.1 语法解析' -Ok $allOk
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

    $childArgs = @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-File', $dispatchPath,
        '-PromptFile', $tempBrief,
        '-Title', '测试预览',
        '-DryRun'
    )

    $result = $null
    try {
        $result = Invoke-PowerShellChild -ArgumentList $childArgs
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

    if (($result.ExitCode -eq 0) -and $hasAnchor) {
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
    [string]$TimeoutSec
)

Write-Output "[STUB] simulated watch script exit __EXIT_CODE__"
exit __EXIT_CODE__
'@

    $tempBrief = New-TempBriefFile -Content $briefContent -Prefix 'dsh-brief-diag'
    $stub53 = Join-Path $env:TEMP ('dsh-watch-stub-53-' + [guid]::NewGuid().ToString('N') + '.ps1')
    $stub125 = Join-Path $env:TEMP ('dsh-watch-stub-125-' + [guid]::NewGuid().ToString('N') + '.ps1')
    $ok = $false

    try {
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        [System.IO.File]::WriteAllText($stub53, ($stubTemplate.Replace('__EXIT_CODE__', '53')), $utf8Bom)
        [System.IO.File]::WriteAllText($stub125, ($stubTemplate.Replace('__EXIT_CODE__', '125')), $utf8Bom)
        Write-Detail ('[INFO] 临时任务书: ' + [System.IO.Path]::GetFileName($tempBrief))
        Write-Detail ('[INFO] 桩脚本: ' + [System.IO.Path]::GetFileName($stub53) + ' / ' + [System.IO.Path]::GetFileName($stub125))

        $allOk = $true

        # 1) 桩返回 53：必须透传 exit 53，并给出 Magpie 网关可达性诊断。
        $args53 = @(
            '-NoProfile',
            '-ExecutionPolicy', 'Bypass',
            '-File', $dispatchPath,
            '-PromptFile', $tempBrief,
            '-Title', '诊断桩53',
            '-WatchScript', $stub53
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
            '-WatchScript', $stub125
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

        $hasUpgradeArgs = ((Test-TextContains -Text $result125.Output -Expected 'workbuddy/deepseek-v4-pro') -and
            (Test-TextContains -Text $result125.Output -Expected '-ReasoningEffort low') -and
            (Test-TextContains -Text $result125.Output -Expected '-TimeoutSec 600'))
        if ($hasUpgradeArgs) {
            Write-Detail '[PASS] 输出包含升级重跑命令（-Model workbuddy/deepseek-v4-pro -ReasoningEffort low -TimeoutSec 600）'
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
        Write-Detail '[INFO] 临时任务书与桩脚本已清理'
    }

    Write-CaseVerdict -Index 11 -Title $title -Ok $ok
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
