# new-brief.ps1
# 一键生成四段式任务书骨架（Windows PowerShell 5.1 兼容）
# 本文件必须保存为 UTF-8 with BOM，否则 PS 5.1 会把中文注释解析成乱码并报语法错误。
#
# 用法示例：
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\new-brief.ps1 `
#       -Type task -Name fix-validator -Goal "补齐白名单校验" -OutDir input\briefs
#
# 约定：
#   - 文件名固定为 <yyyyMMdd>-<Name>.md，写入 UTF-8 无 BOM；
#   - 模板与提示脚本始终按本脚本上级目录（插件安装根目录）定位，与调用目录无关；
#   - -OutDir 默认 <当前目录>\input\briefs，相对路径按当前工作目录解析；
#   - 目标文件已存在时默认 exit 1，需显式传 -Force 才覆盖。

[CmdletBinding()]
param(
    [ValidateSet("task", "scout")]
    [string]$Type = "task",

    # 任务短标识：仅用于文件名，非法文件名字符会被过滤为 '-'。
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$Name,

    # 可选：非空时替换模板中「# 任务目标」标题下的第一行占位内容。
    [string]$Goal = "",

    # 输出目录；默认 <当前目录>\input\briefs，相对路径按当前工作目录解析，目录不存在时自动创建。
    [string]$OutDir = "",

    # 目标文件已存在时覆盖。
    [switch]$Force,

    # 可选：读取该文件前 60 行注入「# 上下文包」；相对路径按工作区根目录解析。
    [string]$ContextFrom = ""
)

$ErrorActionPreference = "Stop"

# ---------------------------------------------------------------- 通用工具

function Get-WorkspaceRoot {
    # 插件安装根目录 = 本脚本所在目录（scripts）的上级目录；模板与提示脚本始终基于此定位。
    if (-not [string]::IsNullOrWhiteSpace($PSScriptRoot)) {
        return [System.IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
    }

    return [System.IO.Path]::GetFullPath((Get-Location).Path)
}

function Resolve-OutDirPath {
    param(
        [string]$BaseDir,
        [string]$Path
    )

    if ([System.IO.Path]::IsPathRooted($Path)) {
        return [System.IO.Path]::GetFullPath($Path)
    }

    return [System.IO.Path]::GetFullPath((Join-Path $BaseDir $Path))
}

# 过滤 Windows 文件名非法字符，压缩连续 '-'，去掉首尾空格/点/横线。
function Get-SafeName {
    param([string]$RawName)

    $invalidChars = [System.IO.Path]::GetInvalidFileNameChars()
    $builder = New-Object System.Text.StringBuilder

    foreach ($ch in $RawName.ToCharArray()) {
        $isInvalid = $false
        for ($i = 0; $i -lt $invalidChars.Length; $i++) {
            if ($invalidChars[$i] -eq $ch) {
                $isInvalid = $true
                break
            }
        }

        if ($isInvalid) {
            [void]$builder.Append('-')
        } else {
            [void]$builder.Append($ch)
        }
    }

    $safe = $builder.ToString()
    $safe = $safe -replace '-{2,}', '-'
    $safe = $safe.Trim()
    $safe = $safe -replace '^[\.\-\s]+', ''
    $safe = $safe -replace '[\.\-\s]+$', ''

    return $safe
}

# 将「# 任务目标」标题下的首行正文替换为 -Goal 内容；Goal 为空时原样返回。
function Set-GoalSection {
    param(
        [string[]]$Lines,
        [string]$GoalText
    )

    $headingIndex = -1
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i] -match '^#\s+任务目标\s*$') {
            $headingIndex = $i
            break
        }
    }

    if ($headingIndex -lt 0) {
        return $null
    }

    $goalLines = @($GoalText -split '\r\n|\n|\r')

    # 定位标题后、下一个 "# " 标题前的第一行非空正文。
    $bodyIndex = -1
    for ($j = $headingIndex + 1; $j -lt $Lines.Count; $j++) {
        if ($Lines[$j] -match '^#\s+') {
            break
        }
        if (-not [string]::IsNullOrWhiteSpace($Lines[$j])) {
            $bodyIndex = $j
            break
        }
    }

    $result = New-Object 'System.Collections.Generic.List[string]'
    for ($k = 0; $k -lt $Lines.Count; $k++) {
        if (($bodyIndex -ge 0) -and ($k -eq $bodyIndex)) {
            foreach ($goalLine in $goalLines) {
                $result.Add($goalLine)
            }
            continue
        }

        $result.Add($Lines[$k])
    }

    # 章节存在但正文为空：在标题后补一行空行 + 目标内容。
    if ($bodyIndex -lt 0) {
        $result = New-Object 'System.Collections.Generic.List[string]'
        for ($k = 0; $k -lt $Lines.Count; $k++) {
            $result.Add($Lines[$k])
            if ($k -eq $headingIndex) {
                $result.Add('')
                foreach ($goalLine in $goalLines) {
                    $result.Add($goalLine)
                }
            }
        }
    }

    return $result.ToArray()
}

# 将上下文正文写入「# 上下文包」章节；章节不存在时在「# 禁止触碰边界」前插入。
function Set-ContextSection {
    param(
        [string[]]$Lines,
        [string[]]$ContextLines
    )

    $result = New-Object 'System.Collections.Generic.List[string]'
    $headingPattern = '^#\s+上下文包\s*$'
    $headingIndex = -1

    for ($i = 0; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i] -match $headingPattern) {
            $headingIndex = $i
            break
        }
    }

    if ($headingIndex -ge 0) {
        # 章节已存在：整体替换其正文（下一个 "# " 标题之前）。
        $endIndex = $Lines.Count
        for ($j = $headingIndex + 1; $j -lt $Lines.Count; $j++) {
            if ($Lines[$j] -match '^#\s+') {
                $endIndex = $j
                break
            }
        }

        for ($k = 0; $k -le $headingIndex; $k++) {
            $result.Add($Lines[$k])
        }
        $result.Add('')
        foreach ($contextLine in $ContextLines) {
            $result.Add($contextLine)
        }

        if ($endIndex -lt $Lines.Count) {
            $result.Add('')
            for ($k = $endIndex; $k -lt $Lines.Count; $k++) {
                $result.Add($Lines[$k])
            }
        }

        return $result.ToArray()
    }

    # 章节不存在：在「# 禁止触碰边界」前插入；无该章节则追加到末尾。
    $boundaryIndex = -1
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i] -match '^#\s+禁止触碰边界\s*$') {
            $boundaryIndex = $i
            break
        }
    }

    if ($boundaryIndex -lt 0) {
        foreach ($line in $Lines) {
            $result.Add($line)
        }
        if (($result.Count -gt 0) -and (-not [string]::IsNullOrWhiteSpace($result[$result.Count - 1]))) {
            $result.Add('')
        }
        $result.Add('# 上下文包')
        $result.Add('')
        foreach ($contextLine in $ContextLines) {
            $result.Add($contextLine)
        }

        return $result.ToArray()
    }

    for ($k = 0; $k -lt $boundaryIndex; $k++) {
        $result.Add($Lines[$k])
    }
    if (($result.Count -gt 0) -and (-not [string]::IsNullOrWhiteSpace($result[$result.Count - 1]))) {
        $result.Add('')
    }
    $result.Add('# 上下文包')
    $result.Add('')
    foreach ($contextLine in $ContextLines) {
        $result.Add($contextLine)
    }
    $result.Add('')
    for ($k = $boundaryIndex; $k -lt $Lines.Count; $k++) {
        $result.Add($Lines[$k])
    }

    return $result.ToArray()
}

function Write-FailAndExit {
    param([string]$Message)
    Write-Output ('[FAIL] ' + $Message)
    exit 1
}

# ---------------------------------------------------------------- 主流程

$workspaceRoot = Get-WorkspaceRoot
# 输出目录以调用方当前目录为基准；模板与提示脚本仍按插件安装根目录定位。
$currentDir = (Get-Location).Path
$safeName = Get-SafeName -RawName $Name

if ([string]::IsNullOrWhiteSpace($safeName)) {
    Write-FailAndExit ('-Name 过滤非法文件名字符后为空，请换一个短标识。原始值: ' + $Name)
}

if ($Type -eq 'scout') {
    $templateName = 'scout-brief.template.md'
    $mode = 'read-only'
} else {
    $templateName = 'task-brief.template.md'
    $mode = 'workspace-write'
}

$templatePath = Join-Path $workspaceRoot ('templates\' + $templateName)

if (-not [System.IO.File]::Exists($templatePath)) {
    Write-FailAndExit ('模板不存在: ' + $templatePath)
}

if ([string]::IsNullOrWhiteSpace($OutDir)) {
    $outDirSpec = 'input\briefs'
} else {
    $outDirSpec = $OutDir
}

try {
    $outDirPath = Resolve-OutDirPath -BaseDir $currentDir -Path $outDirSpec
} catch {
    Write-FailAndExit ('-OutDir 路径解析失败: ' + $_.Exception.Message)
}

$fileName = (Get-Date -Format 'yyyyMMdd') + '-' + $safeName + '.md'
$targetPath = Join-Path $outDirPath $fileName

if ([System.IO.File]::Exists($targetPath) -and (-not $Force)) {
    Write-FailAndExit ('目标文件已存在: ' + $targetPath + '（如需覆盖请追加 -Force）')
}

$content = ''
try {
    $content = [System.IO.File]::ReadAllText($templatePath, [System.Text.Encoding]::UTF8)
    $content = $content.TrimStart([char]0xFEFF)
} catch {
    Write-FailAndExit ('模板读取失败: ' + $_.Exception.Message)
}

if ([string]::IsNullOrWhiteSpace($content)) {
    Write-FailAndExit ('模板内容为空: ' + $templatePath)
}

$lines = @($content -split '\r\n|\n|\r')

if (-not [string]::IsNullOrWhiteSpace($Goal)) {
    $goalText = $Goal.Trim()
    $replaced = Set-GoalSection -Lines $lines -GoalText $goalText

    if ($null -eq $replaced) {
        Write-FailAndExit ('模板缺少「# 任务目标」章节，无法写入 -Goal: ' + $templatePath)
    }

    $lines = @($replaced)
}

if (-not [string]::IsNullOrWhiteSpace($ContextFrom)) {
    # -ContextFrom：路径存在性先校验，最多注入前 60 行，其余以省略提示收尾。
    try {
        if ([System.IO.Path]::IsPathRooted($ContextFrom)) {
            $contextPath = [System.IO.Path]::GetFullPath($ContextFrom)
        } else {
            $contextPath = [System.IO.Path]::GetFullPath((Join-Path $workspaceRoot $ContextFrom))
        }
    } catch {
        Write-FailAndExit ('-ContextFrom 路径解析失败: ' + $_.Exception.Message)
    }

    if (-not [System.IO.File]::Exists($contextPath)) {
        Write-FailAndExit ('-ContextFrom 文件不存在: ' + $contextPath)
    }

    $contextRaw = ''
    try {
        $contextRaw = [System.IO.File]::ReadAllText($contextPath, [System.Text.Encoding]::UTF8)
        $contextRaw = $contextRaw.TrimStart([char]0xFEFF)
    } catch {
        Write-FailAndExit ('-ContextFrom 文件读取失败: ' + $_.Exception.Message)
    }

    $contextLimit = 60
    $contextLines = New-Object 'System.Collections.Generic.List[string]'

    if ([string]::IsNullOrWhiteSpace($contextRaw)) {
        $contextLines.Add('（-ContextFrom 文件为空，无可用上下文）')
    } else {
        $contextAllLines = @($contextRaw -split '\r\n|\n|\r')
        $takeCount = [System.Math]::Min($contextAllLines.Count, $contextLimit)

        for ($i = 0; $i -lt $takeCount; $i++) {
            $contextLines.Add($contextAllLines[$i])
        }

        if ($contextAllLines.Count -gt $contextLimit) {
            $contextLines.Add('')
            $contextLines.Add('> 已省略后续内容（仅注入前 ' + $contextLimit + ' 行），完整文件: ' + $contextPath)
        }
    }

    $withContext = Set-ContextSection -Lines $lines -ContextLines $contextLines.ToArray()
    $lines = @($withContext)
}

$newContent = ($lines -join "`r`n")

try {
    if (-not [System.IO.Directory]::Exists($outDirPath)) {
        [void][System.IO.Directory]::CreateDirectory($outDirPath)
        Write-Output ('[INFO] 已创建输出目录: ' + $outDirPath)
    }
} catch {
    Write-FailAndExit ('输出目录创建失败: ' + $_.Exception.Message)
}

try {
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($targetPath, $newContent, $utf8NoBom)
} catch {
    Write-FailAndExit ('任务书写入失败: ' + $_.Exception.Message)
}

$validatorPath = Join-Path $workspaceRoot 'scripts\validate-brief.ps1'
$dispatchPath = Join-Path $workspaceRoot 'scripts\dispatch-dsh.ps1'

Write-Output ('[OK] 已生成任务书: ' + $targetPath)
Write-Output ''
Write-Output '下一步建议（依次执行）：'
Write-Output ('  1) 补全四段内容后校验：')
Write-Output ('     powershell -NoProfile -ExecutionPolicy Bypass -File "' + $validatorPath + '" -PromptFile "' + $targetPath + '" -Mode ' + $mode)
Write-Output ('  2) 校验通过后预览派发命令：')
Write-Output ('     powershell -NoProfile -ExecutionPolicy Bypass -File "' + $dispatchPath + '" -PromptFile "' + $targetPath + '" -Title "' + $safeName + '" -Mode ' + $mode + ' -DryRun')
Write-Output ('  3) 正式派发时去掉 -DryRun（确认看板监听已就绪）。')

exit 0
