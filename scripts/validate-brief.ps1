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
    [string]$Mode = "workspace-write",

    # 可选：跳过中文占位符检查（默认关闭）。仅用于校验 templates/*.template.md 自身。
    [switch]$AllowPlaceholders,

    # 可选：任务书行数软上限（默认 150 行）；超限默认仅 WARN，不改变 exit code。
    [ValidateRange(20, 5000)]
    [int]$MaxLines = 150,

    # 可选：行数超过 -MaxLines 时记录 FAIL 并拦截。
    [switch]$StrictSize,

    # 可选：缺少或为空的「# 回执要求」记录 FAIL 并拦截。
    [switch]$StrictReceipt
)

$ErrorActionPreference = "Stop"

$results = New-Object 'System.Collections.Generic.List[object]'
$warnings = New-Object 'System.Collections.Generic.List[string]'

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

# 记录不参与 exit code 的告警，默认仅在摘要后打印明细。
function Add-WarnResult {
    param([string]$Message)

    $warnings.Add($Message)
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
        Index         = $headingIndex
    }
}

# 返回章节标题行之后、下一个 "# " 标题之前的正文区间（含首尾索引）。
function Get-SectionRange {
    param(
        [string[]]$Lines,
        [string]$Title
    )

    $headingPattern = '^#\s+' + [System.Text.RegularExpressions.Regex]::Escape($Title) + '\s*$'
    $startIndex = -1

    for ($i = 0; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i] -match $headingPattern) {
            $startIndex = $i
            break
        }
    }

    if ($startIndex -lt 0) {
        return [pscustomobject]@{
            Found      = $false
            StartIndex = -1
            EndIndex   = -1
        }
    }

    $endIndex = $Lines.Count - 1
    for ($j = $startIndex + 1; $j -lt $Lines.Count; $j++) {
        if ($Lines[$j] -match '^#\s+') {
            $endIndex = $j - 1
            break
        }
    }

    return [pscustomobject]@{
        Found      = $true
        StartIndex = ($startIndex + 1)
        EndIndex   = $endIndex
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

    # 体积门禁：默认仅 WARN，传 -StrictSize 才计入 FAIL。
    $lineCount = $lines.Count
    if ($lineCount -le $MaxLines) {
        Add-CheckResult -Ok $true -Message ("行数体积在软上限内（" + $lineCount + " <= " + $MaxLines + " 行）")
    } elseif ($StrictSize) {
        Add-CheckResult -Ok $false -Message ("任务书体积超限（" + $lineCount + " > " + $MaxLines + " 行），-StrictSize 已拦截，请精简上下文包")
    } else {
        Add-WarnResult ("任务书体积超过软上限（" + $lineCount + " > " + $MaxLines + " 行），建议精简；如需拦截请传 -StrictSize")
    }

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

    # 必填章节顺序：任务目标 -> 允许改动文件白名单 -> 禁止触碰边界，必须严格先此后彼。
    $orderedSections = New-Object 'System.Collections.Generic.List[object]'
    foreach ($sectionTitle in $requiredSections) {
        $sectionInfo = Get-SectionInfo -Lines $lines -Title $sectionTitle
        if ($sectionInfo.Found) {
            $orderedSections.Add([pscustomobject]@{
                Title = $sectionTitle
                Index = $sectionInfo.Index
            })
        }
    }

    if ($orderedSections.Count -eq $requiredSections.Count) {
        $orderOk = $true
        $previousIndex = -1
        foreach ($ordered in $orderedSections) {
            if ($ordered.Index -le $previousIndex) {
                $orderOk = $false
                break
            }
            $previousIndex = $ordered.Index
        }

        $actualOrder = (($orderedSections | ForEach-Object { '# ' + $_.Title + '（第 ' + ($_.Index + 1) + ' 行）' }) -join ' -> ')
        if ($orderOk) {
            Add-CheckResult -Ok $true -Message ("必填章节顺序正确: " + $actualOrder)
        } else {
            Add-CheckResult -Ok $false -Message ("必填章节顺序错误，必须按「任务目标 -> 允许改动文件白名单 -> 禁止触碰边界」先后排列；实际: " + $actualOrder)
        }
    }

    # 一级标题唯一性：同名 "# " 标题不得重复出现（跳过 ``` 围栏代码块内的行）。
    $levelOneTitles = New-Object 'System.Collections.Generic.List[object]'
    $inFenceBlock = $false

    for ($i = 0; $i -lt $lines.Count; $i++) {
        $headingLine = $lines[$i]

        if ($headingLine.Trim().StartsWith('```')) {
            $inFenceBlock = -not $inFenceBlock
            continue
        }

        if ($inFenceBlock) {
            continue
        }

        if ($headingLine -match '^#\s+(.+?)\s*$') {
            $levelOneTitles.Add([pscustomobject]@{
                Title = $Matches[1].Trim()
                Line  = ($i + 1)
            })
        }
    }

    $titleStats = @{}
    foreach ($heading in $levelOneTitles) {
        if ($titleStats.ContainsKey($heading.Title)) {
            $titleStats[$heading.Title].Count = $titleStats[$heading.Title].Count + 1
            $titleStats[$heading.Title].Lines.Add($heading.Line)
        } else {
            $headingLines = New-Object 'System.Collections.Generic.List[int]'
            $headingLines.Add($heading.Line)
            $titleStats[$heading.Title] = [pscustomobject]@{
                Count = 1
                Lines = $headingLines
            }
        }
    }

    $duplicateHits = New-Object 'System.Collections.Generic.List[string]'
    foreach ($titleKey in @($titleStats.Keys | Sort-Object)) {
        $stat = $titleStats[$titleKey]
        if ($stat.Count -gt 1) {
            $lineText = (($stat.Lines | ForEach-Object { [string]$_ }) -join '、')
            $duplicateHits.Add('# ' + $titleKey + '（第 ' + $lineText + ' 行）')
        }
    }

    if ($duplicateHits.Count -eq 0) {
        Add-CheckResult -Ok $true -Message ("一级标题唯一（共 " + $levelOneTitles.Count + " 个 # 标题，无重名）")
    } else {
        Add-CheckResult -Ok $false -Message ("一级标题存在重名，同名 # 标题只能出现一次 -> " + ($duplicateHits -join ' | '))
    }

    # workspace-write 必须写明具体要求：优先 # 具体要求，其次 # 任务要求，正文不得为空。
    if ($Mode -eq "workspace-write") {
        $requirementTitle = "具体要求"
        $requirementSection = Get-SectionInfo -Lines $lines -Title $requirementTitle

        if (-not $requirementSection.Found) {
            $requirementTitle = "任务要求"
            $requirementSection = Get-SectionInfo -Lines $lines -Title $requirementTitle
        }

        if (-not $requirementSection.Found) {
            Add-WarnResult ("Mode=workspace-write 建议包含 # 具体要求 或 # 任务要求（作为逐条自检依据），当前缺失")
        } elseif ($requirementSection.HasBody) {
            Add-CheckResult -Ok $true -Message ("章节正文非空: # " + $requirementTitle)
        } else {
            Add-CheckResult -Ok $false -Message ("章节正文为空: # " + $requirementTitle + "（Mode=workspace-write 必须写明具体要求）")
        }
    }

    # 白名单深层校验：列表项必须是精确文件路径；只读模式下不得声明写操作。
    $whitelistRange = Get-SectionRange -Lines $lines -Title "允许改动文件白名单"

    if ($whitelistRange.Found) {
        $listItemPattern = '^\s*[-*]\s+'
        $writeKeywords = @('新建', '修改', '覆写', '删除', '新增', '写入')
        # 写操作动词必须紧邻这些否定词之后才算被否定（不得/禁止/严禁/不要 先于 不 判定）。
        $negationKeywords = @('不得', '禁止', '严禁', '不要', '不', '无', '非')
        # 整行只读声明前缀：命中即整行豁免，不再逐词判定。
        $readOnlyStatementPrefixes = @('无改动', '不修改', '仅只读', '禁止', '严禁', '无')
        $wildcardHits = New-Object 'System.Collections.Generic.List[string]'
        $readOnlyWriteHits = New-Object 'System.Collections.Generic.List[string]'

        for ($i = $whitelistRange.StartIndex; $i -le $whitelistRange.EndIndex; $i++) {
            $line = $lines[$i]
            if ([string]::IsNullOrWhiteSpace($line)) {
                continue
            }

            $lineNo = $i + 1

            # 1) 列表项禁止 * 通配符与 .. 路径回溯。
            if ($line -match $listItemPattern) {
                $itemText = ($line -replace $listItemPattern, '')
                if (($itemText -match '\*') -or ($itemText -match '(^|[\\/])\.\.([\\/]|$)')) {
                    $wildcardHits.Add("第 " + $lineNo + " 行: " + $line.Trim())
                }
            }

            # 2) 只读模式：仅「整行只读声明」或「动词紧邻否定词」才豁免，避免整行被一个“不”字整体放过。
            #    引用块（> 开头）是模板中的说明性注解而非白名单条目，不参与写操作判定。
            $isAnnotationLine = ($line -match '^\s*>')
            if (($Mode -eq "read-only") -and (-not $isAnnotationLine)) {
                $statementText = $line.Trim()
                if ($line -match $listItemPattern) {
                    $statementText = ($line -replace $listItemPattern, '').Trim()
                }

                $isReadOnlyStatement = $false
                foreach ($prefix in $readOnlyStatementPrefixes) {
                    if ($statementText.StartsWith($prefix, [System.StringComparison]::Ordinal)) {
                        $isReadOnlyStatement = $true
                        break
                    }
                }

                if (-not $isReadOnlyStatement) {
                    $writeOp = ""

                    foreach ($keyword in $writeKeywords) {
                        $searchIndex = 0

                        while ($searchIndex -lt $line.Length) {
                            $hitIndex = $line.IndexOf($keyword, $searchIndex, [System.StringComparison]::Ordinal)

                            if ($hitIndex -lt 0) {
                                break
                            }

                            # 只承认紧邻在否定词之后的动词，例如「不修改」「禁止删除」。
                            $headText = $line.Substring(0, $hitIndex)
                            $negatedHere = $false
                            foreach ($negation in $negationKeywords) {
                                if ($headText.EndsWith($negation, [System.StringComparison]::Ordinal)) {
                                    $negatedHere = $true
                                    break
                                }
                            }

                            if (-not $negatedHere) {
                                $writeOp = $keyword
                                break
                            }

                            $searchIndex = $hitIndex + $keyword.Length
                        }

                        if ($writeOp.Length -gt 0) {
                            break
                        }
                    }

                    if ($writeOp.Length -gt 0) {
                        $readOnlyWriteHits.Add("第 " + $lineNo + " 行（" + $writeOp + "）: " + $line.Trim())
                    }
                }
            }
        }

        if ($wildcardHits.Count -eq 0) {
            Add-CheckResult -Ok $true -Message "白名单列表项均为精确路径（无 * 通配符、无 .. 路径回溯）"
        } else {
            Add-CheckResult -Ok $false -Message ("白名单必须列出精确文件路径，禁止 * 通配符与 .. 路径回溯 -> " + ($wildcardHits -join " | "))
        }

        if ($Mode -eq "read-only") {
            if ($readOnlyWriteHits.Count -eq 0) {
                Add-CheckResult -Ok $true -Message "只读模式白名单未声明写操作"
            } else {
                Add-CheckResult -Ok $false -Message ("只读模式白名单不得声明写操作（新建/修改/覆写/删除/新增/写入） -> " + ($readOnlyWriteHits -join " | "))
            }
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

    # 回执要求：默认缺失/为空仅 WARN，传 -StrictReceipt 才计入 FAIL。
    $receiptSection = Get-SectionInfo -Lines $lines -Title "回执要求"

    if (($receiptSection.Found) -and ($receiptSection.HasBody)) {
        Add-CheckResult -Ok $true -Message "章节存在: # 回执要求"
        Add-CheckResult -Ok $true -Message "章节正文非空: # 回执要求"
    } elseif ($StrictReceipt) {
        Add-CheckResult -Ok $false -Message ("缺少或为空的回执要求章节，-StrictReceipt 已拦截；请补充精简回执约定 -> # 回执要求")
    } else {
        Add-WarnResult ("缺少或为空的回执要求章节，建议补充精简回执约定 -> # 回执要求")
    }

    # 占位符检查：传 -AllowPlaceholders 时整体跳过（用于校验 templates/*.template.md 自身）。
    if (-not $AllowPlaceholders) {
        # 1) 提醒类文本：只匹配明确的“待替换/未替换”提醒。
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

        # 2) 未替换的中文占位符：只扫描非引用行（不以 > 开头）与非注释行（<!-- ... -->）。
        $anglePattern = '<[\u4e00-\u9fa5][^>\r\n]{1,50}>'
        $angleHits = New-Object 'System.Collections.Generic.List[string]'
        $inHtmlComment = $false

        for ($i = 0; $i -lt $lines.Count; $i++) {
            $rawLine = $lines[$i]
            $trimmed = $rawLine.Trim()

            # 跨行 HTML 注释内部不参与判定。
            if ($inHtmlComment) {
                if ($trimmed.IndexOf('-->') -ge 0) {
                    $inHtmlComment = $false
                }
                continue
            }

            if ([string]::IsNullOrWhiteSpace($trimmed)) {
                continue
            }

            # 引用行不参与判定。
            if ($trimmed.StartsWith('>')) {
                continue
            }

            # 整行注释；未闭合则进入跨行注释状态。
            if ($trimmed.StartsWith('<!--')) {
                if ($trimmed.IndexOf('-->') -lt 0) {
                    $inHtmlComment = $true
                }
                continue
            }

            # 剥离行内注释后再匹配。
            $scanText = $rawLine
            $inlineCommentStart = $scanText.IndexOf('<!--')
            if ($inlineCommentStart -ge 0) {
                $inlineCommentEnd = $scanText.IndexOf('-->', $inlineCommentStart)
                if ($inlineCommentEnd -ge 0) {
                    $scanText = $scanText.Substring(0, $inlineCommentStart) + ' ' + $scanText.Substring($inlineCommentEnd + 3)
                } else {
                    $scanText = $scanText.Substring(0, $inlineCommentStart)
                }
            }

            foreach ($found in [System.Text.RegularExpressions.Regex]::Matches($scanText, $anglePattern)) {
                $angleHits.Add(("第 " + ($i + 1) + " 行: " + $found.Value))
                break
            }
        }

        if ($angleHits.Count -eq 0) {
            Add-CheckResult -Ok $true -Message "未发现未替换的中文占位符（<> 形式）"
        } else {
            Add-CheckResult -Ok $false -Message ("发现未替换的中文占位符，须替换为实际内容（模板可用 -AllowPlaceholders） -> " + ($angleHits -join " | "))
        }
    }
}

$failCount = @($results | Where-Object { -not $_.Ok }).Count
$warnCount = $warnings.Count

if ($failCount -eq 0) {
    if ($warnCount -gt 0) {
        Write-Output ("[PASS] 任务书校验通过（Mode=" + $Mode + "）；" + $warnCount + " 项 [WARN] 不拦截，exit 0")
    } else {
        Write-Output ("[PASS] 任务书校验通过（Mode=" + $Mode + "）")
    }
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

foreach ($warning in $warnings) {
    Write-Output ("  [WARN] " + $warning)
}

Write-Output ("  文件: " + $fullPath)

if ($failCount -eq 0) {
    exit 0
}

exit 1
