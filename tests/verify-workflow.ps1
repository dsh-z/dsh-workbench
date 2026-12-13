# verify-workflow.ps1
# 反重力指挥 DSH 规范工作台 · 自动化校验（Windows PowerShell 5.1 兼容）
# 本文件必须保存为 UTF-8 with BOM，否则 PS 5.1 会把中文注释解析成乱码并报语法错误。
#
# 覆盖 5 项断言：
#   Case 1  scripts/*.ps1 与 tests/*.ps1 均为 UTF-8 BOM 且可被 PS 5.1 解析器解析
#   Case 2  .dsh-project 存在、首行非空且长度 <= 60
#   Case 3  validate-brief.ps1 对两份模板（workspace-write / read-only）均返回 0
#   Case 4  缺少「# 禁止触碰边界」的临时任务书必须返回非 0
#   Case 5  dispatch-dsh.ps1 -DryRun 返回 0 且输出含项目锚点「反重力指挥dsh」
#
# 用法：
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\verify-workflow.ps1
# 全部通过 exit 0；任一失败 exit 1。

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$script:CaseTotal = 5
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
            '-Mode', $target.Mode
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

    $childArgs = @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-File', $dispatchPath,
        '-PromptFile', 'templates\scout-brief.template.md',
        '-Title', '测试预览',
        '-DryRun'
    )

    $result = Invoke-PowerShellChild -ArgumentList $childArgs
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
