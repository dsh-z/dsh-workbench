# validate-brief.ps1
# 四段式任务书校验脚本（Windows PowerShell 5.1 兼容）
# 用法示例：
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\validate-brief.ps1 `
#       -PromptFile .\templates\task-brief.template.md -Mode workspace-write

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$PromptFile,

    [ValidateSet("read-only", "workspace-write")]
    [string]$Mode = "workspace-write"
)

$ErrorActionPreference = "Stop"

$results = New-Object 'System.Collections.Generic.List[object]'

function Add-CheckResult {
    param(
        [bool]$Ok,
        [string]$Message
    )

    $results.Add([pscustomobject]@{
        Ok      = $Ok
        Message = $Message
    })
}

function Resolve-FullPath {
    param([string]$Path)

    if ([System.IO.Path]::IsPathRooted($Path)) {
        return [System.IO.Path]::GetFullPath($Path)
    }

    return [System.IO.Path]::GetFullPath((Join-Path (Get-Location).Path $Path))
}

function Get-SectionInfo {
    param(
        [string[]]$Lines,
        [string]$Title
    )

    $headingPattern = '^#\s+' + [System.Text.RegularExpressions.Regex]::Escape($Title) + '\s*$'
    $headingIndex = -1

    for ($i = 0; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i] -match $headingPattern) {
            $headingIndex = $i
            break
        }
    }

    $hasBody = $false
    $firstBodyLine = ""

    if ($headingIndex -ge 0) {
        for ($j = $headingIndex + 1; $j -lt $Lines.Count; $j++) {
            # 正文范围为当前章节标题之后，直到下一个 "# ..." 标题或文件结束。
            if ($Lines[$j] -match '^#\s+') {
                break
            }
            if (-not [string]::IsNullOrWhiteSpace($Lines[$j])) {
                $hasBody = $true
                $firstBodyLine = $Lines[$j].Trim()
                break
            }
        }
    }

    return [pscustomobject]@{
        Found         = ($headingIndex -ge 0)
        HasBody       = $hasBody
        FirstBodyLine = $firstBodyLine
    }
}

try {
    $fullPath = Resolve-FullPath -Path $PromptFile
} catch {
    Write-Output "[FAIL] 任务书校验失败：无法解析 PromptFile 路径。"
    Write-Output ("  [FAIL] " + $_.Exception.Message)
    exit 1
}

$fileExists = [System.IO.File]::Exists($fullPath)
Add-CheckResult -Ok $fileExists -Message ("文件存在: " + $fullPath)

$content = ""
$canAnalyze = $false
$readFailed = $false

if ($fileExists) {
    try {
        $content = [System.IO.File]::ReadAllText($fullPath, [System.Text.Encoding]::UTF8)
        $content = $content.TrimStart([char]0xFEFF)
        $canAnalyze = -not [string]::IsNullOrWhiteSpace($content)
    } catch {
        Add-CheckResult -Ok $false -Message ("文件读取失败: " + $_.Exception.Message)
        $readFailed = $true
    }

    if (-not $readFailed) {
        if (-not [string]::IsNullOrWhiteSpace($content)) {
            Add-CheckResult -Ok $true -Message "内容非空"
        } else {
            Add-CheckResult -Ok $false -Message "内容为空"
        }
    }
}

if ($canAnalyze) {
    $lines = @($content -split '\r\n|\n|\r')

    $requiredSections = @("任务目标", "允许改动文件白名单", "禁止触碰边界")
    foreach ($sectionTitle in $requiredSections) {
        $section = Get-SectionInfo -Lines $lines -Title $sectionTitle

        if ($section.Found) {
            Add-CheckResult -Ok $true -Message ("章节存在: # " + $sectionTitle)
            if ($section.HasBody) {
                Add-CheckResult -Ok $true -Message ("章节正文非空: # " + $sectionTitle)
            } else {
                Add-CheckResult -Ok $false -Message ("章节正文为空: # " + $sectionTitle)
            }
        } else {
            Add-CheckResult -Ok $false -Message ("缺少章节: # " + $sectionTitle)
        }
    }

    if ($Mode -eq "workspace-write") {
        $acceptanceTitles = @("指定验收命令")
    } else {
        $acceptanceTitles = @("指定验收命令", "勘察内容与输出要求")
    }

    $acceptanceFound = $false
    foreach ($acceptanceTitle in $acceptanceTitles) {
        $section = Get-SectionInfo -Lines $lines -Title $acceptanceTitle

        if ($section.Found) {
            $acceptanceFound = $true
            Add-CheckResult -Ok $true -Message ("验收/输出章节存在: # " + $acceptanceTitle)
            if ($section.HasBody) {
                Add-CheckResult -Ok $true -Message ("章节正文非空: # " + $acceptanceTitle)
            } else {
                Add-CheckResult -Ok $false -Message ("章节正文为空: # " + $acceptanceTitle)
            }
        }
    }

    if (-not $acceptanceFound) {
        $acceptanceHint = ($acceptanceTitles | ForEach-Object { "# " + $_ }) -join " 或 "
        Add-CheckResult -Ok $false -Message ("缺少验收/输出章节，Mode=" + $Mode + " 需包含: " + $acceptanceHint)
    }

    # 未替换占位符提醒：只扫描非空行，且只匹配明确的“待替换/未替换”提醒文本，
    # 不把模板中的 <> 示例当作错误，避免误杀模板演示。
    $placeholderPatterns = @(
        '未替换(的)?占位符',
        '占位符(尚未|还未|未)替换',
        '请(先)?替换(所有)?占位符',
        '【\s*(待填写|待补充|未替换|占位符)\s*】',
        '<\s*(待填写|待补充|未替换)\s*>',
        '(?i)(待替换|待填写|待补充|待补全|未填写)',
        '(?i)TODO\s*[:：]?\s*(替换|补充|填写|待补)'
    )

    $placeholderHits = New-Object 'System.Collections.Generic.List[string]'
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ([string]::IsNullOrWhiteSpace($lines[$i])) {
            continue
        }

        foreach ($pattern in $placeholderPatterns) {
            if ($lines[$i] -match $pattern) {
                $placeholderHits.Add(("第 " + ($i + 1) + " 行: " + $lines[$i].Trim()))
                break
            }
        }
    }

    if ($placeholderHits.Count -eq 0) {
        Add-CheckResult -Ok $true -Message "未发现未替换的占位符提醒"
    } else {
        Add-CheckResult -Ok $false -Message ("发现未替换的占位符提醒 -> " + ($placeholderHits -join " | "))
    }
}

$failCount = @($results | Where-Object { -not $_.Ok }).Count

if ($failCount -eq 0) {
    Write-Output ("[PASS] 任务书校验通过（Mode=" + $Mode + "）")
} else {
    Write-Output ("[FAIL] 任务书校验失败：" + $failCount + " 项不通过（Mode=" + $Mode + "）")
}

foreach ($item in $results) {
    if ($item.Ok) {
        Write-Output ("  [PASS] " + $item.Message)
    } else {
        Write-Output ("  [FAIL] " + $item.Message)
    }
}

Write-Output ("  文件: " + $fullPath)

if ($failCount -eq 0) {
    exit 0
}

exit 1
