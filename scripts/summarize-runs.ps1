# summarize-runs.ps1
# 反重力指挥 DSH · 派发账本汇总、二线升级留痕与压缩接续建议
# 兼容 Windows PowerShell 5.1；本文件保存为 UTF-8 with BOM。
#
# 用法：
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\summarize-runs.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\summarize-runs.ps1 -Date 2026-12-14 -Last 10
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\summarize-runs.ps1 -NoWrite

[CmdletBinding()]
param(
    [string]$WorkDir = (Get-Location).Path,
    [string]$LedgerPath = "",
    [string]$Date = "",
    [ValidateRange(1, 500)][int]$Last = 20,
    [ValidateRange(1, 10)][int]$MaxConsecutiveFailures = 2,
    [string]$OutFile = "",
    [switch]$NoWrite
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------- 通用工具

function Resolve-FullPath {
    param(
        [string]$Path,
        [string]$BaseDir
    )

    if ([System.IO.Path]::IsPathRooted($Path)) {
        return [System.IO.Path]::GetFullPath($Path)
    }

    return [System.IO.Path]::GetFullPath((Join-Path $BaseDir $Path))
}

function Get-TextValue {
    param(
        [object]$Object,
        [string]$Name
    )

    if ($null -eq $Object) {
        return ''
    }

    $property = $Object.PSObject.Properties[$Name]
    if (($null -eq $property) -or ($null -eq $property.Value)) {
        return ''
    }

    return [string]$property.Value
}

function Get-NumberValue {
    param(
        [object]$Object,
        [string]$Name
    )

    if ($null -eq $Object) {
        return $null
    }

    $property = $Object.PSObject.Properties[$Name]
    if (($null -eq $property) -or ($null -eq $property.Value)) {
        return $null
    }

    $value = $property.Value
    if (($value -is [int]) -or ($value -is [long]) -or ($value -is [double]) -or ($value -is [decimal])) {
        return [double]$value
    }

    $number = 0.0
    $text = [string]$value
    $styles = [System.Globalization.NumberStyles]::Float
    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    if ([double]::TryParse($text, $styles, $culture, [ref]$number)) {
        return $number
    }

    return $null
}

function Test-TrueValue {
    param(
        [object]$Object,
        [string]$Name
    )

    if ($null -eq $Object) {
        return $false
    }

    $property = $Object.PSObject.Properties[$Name]
    if (($null -eq $property) -or ($null -eq $property.Value)) {
        return $false
    }

    if ($property.Value -is [bool]) {
        return [bool]$property.Value
    }

    $text = ([string]$property.Value).Trim().ToLowerInvariant()
    return (($text -eq 'true') -or ($text -eq '1') -or ($text -eq 'yes'))
}

function ConvertTo-MarkdownCell {
    param([object]$Value)

    if ($null -eq $Value) {
        return ''
    }

    $text = [string]$Value
    $text = $text -replace "`r`n", ' '
    $text = $text -replace "`n", ' '
    $text = $text -replace "`r", ' '
    $text = $text -replace '\|', '\|'
    return $text.Trim()
}

function ConvertTo-ConsoleText {
    param(
        [object]$Value,
        [int]$MaxLength = 48
    )

    if ($null -eq $Value) {
        return '-'
    }

    $text = [string]$Value
    $text = $text -replace "`r`n", ' '
    $text = $text -replace "`n", ' '
    $text = $text -replace "`r", ' '
    $text = $text.Trim()
    if ($text.Length -eq 0) {
        return '-'
    }
    if ($text.Length -gt $MaxLength) {
        return $text.Substring(0, $MaxLength) + '...'
    }

    return $text
}

function Format-TimeText {
    param(
        [string]$Timestamp,
        [switch]$Short
    )

    if ([string]::IsNullOrWhiteSpace($Timestamp)) {
        return '-'
    }

    $parsed = [datetimeoffset]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::None
    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    if ([datetimeoffset]::TryParse($Timestamp, $culture, $styles, [ref]$parsed)) {
        if ($Short) {
            return $parsed.ToString('MM-dd HH:mm:ss', $culture)
        }
        return $parsed.ToString('yyyy-MM-dd HH:mm:ss', $culture)
    }

    if ($Timestamp.Length -ge 19) {
        $trimmed = $Timestamp.Substring(0, 19).Replace('T', ' ')
        if ($Short) {
            return $trimmed.Substring(5)
        }
        return $trimmed
    }

    return $Timestamp
}

function Get-SortTime {
    param([string]$Timestamp)

    if ([string]::IsNullOrWhiteSpace($Timestamp)) {
        return [datetimeoffset]::MinValue
    }

    $parsed = [datetimeoffset]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::None
    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    if ([datetimeoffset]::TryParse($Timestamp, $culture, $styles, [ref]$parsed)) {
        return $parsed
    }

    return [datetimeoffset]::MinValue
}

function Format-Duration {
    param([double]$Seconds)

    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    return [string]::Format($culture, '{0:0.##}s', $Seconds)
}

function Format-Number {
    param([double]$Value)

    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    return [string]::Format($culture, '{0:N0}', $Value)
}

function Format-Percent {
    param([double]$Value)

    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    return [string]::Format($culture, '{0:0.0}%', $Value)
}

# ---------------------------------------------------------------- 路径与参数

if ([string]::IsNullOrWhiteSpace($WorkDir)) {
    Write-Output '[FAIL] 参数 -WorkDir 不能为空，请传入有效的项目目录。'
    exit 1
}

$baseDir = [System.IO.Path]::GetFullPath($WorkDir)
if ([string]::IsNullOrWhiteSpace($LedgerPath)) {
    $ledgerFull = Join-Path $baseDir 'output\runs\runs.jsonl'
} else {
    $ledgerFull = Resolve-FullPath -Path $LedgerPath -BaseDir $baseDir
}

if ([string]::IsNullOrWhiteSpace($OutFile)) {
    $outFull = Join-Path $baseDir 'output\runs-summary.md'
} else {
    $outFull = Resolve-FullPath -Path $OutFile -BaseDir $baseDir
}

$datePrefix = ''
if (-not [string]::IsNullOrWhiteSpace($Date)) {
    $dateText = $Date.Trim()
    if ($dateText -match '^\d{8}$') {
        $datePrefix = $dateText.Substring(0, 4) + '-' + $dateText.Substring(4, 2) + '-' + $dateText.Substring(6, 2)
    } elseif ($dateText -match '^\d{4}-\d{2}-\d{2}$') {
        $datePrefix = $dateText
    } else {
        Write-Output ('[FAIL] -Date 格式无效: ' + $Date + '（支持 yyyyMMdd 或 yyyy-MM-dd）')
        exit 1
    }

    $parsedDate = [datetime]::MinValue
    $dateCulture = [System.Globalization.CultureInfo]::InvariantCulture
    if (-not [datetime]::TryParseExact($datePrefix, 'yyyy-MM-dd', $dateCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsedDate)) {
        Write-Output ('[FAIL] -Date 不是有效日期: ' + $Date)
        exit 1
    }
}

$rangeLabel = '全量'
if ($datePrefix -ne '') {
    $rangeLabel = $datePrefix + '（按 timestamp 前缀筛选）'
}

# ---------------------------------------------------------------- 读取账本

if (-not [System.IO.File]::Exists($ledgerFull)) {
    Write-Output '[INFO] 尚无派发账本记录'
    exit 0
}

try {
    $rawLines = [System.IO.File]::ReadAllLines($ledgerFull, [System.Text.Encoding]::UTF8)
} catch {
    Write-Output ('[FAIL] 派发账本读取失败: ' + $_.Exception.Message)
    exit 1
}

$records = New-Object System.Collections.ArrayList
$badLineCount = 0

foreach ($rawLine in $rawLines) {
    if ([string]::IsNullOrWhiteSpace($rawLine)) {
        continue
    }

    $entry = $null
    try {
        $entry = $rawLine | ConvertFrom-Json
    } catch {
        $badLineCount = $badLineCount + 1
        continue
    }

    if ($null -eq $entry) {
        $badLineCount = $badLineCount + 1
        continue
    }
    if (-not ($entry -is [System.Management.Automation.PSCustomObject])) {
        $badLineCount = $badLineCount + 1
        continue
    }

    $eventName = (Get-TextValue -Object $entry -Name 'event').Trim()
    if (($eventName -ne 'run') -and ($eventName -ne 'circuit-reset')) {
        continue
    }

    $timestamp = (Get-TextValue -Object $entry -Name 'timestamp').Trim()
    if ($datePrefix -ne '') {
        if (-not $timestamp.StartsWith($datePrefix, [System.StringComparison]::Ordinal)) {
            continue
        }
    }

    $exitCode = 0
    $exitNumber = Get-NumberValue -Object $entry -Name 'exitCode'
    if ($null -ne $exitNumber) {
        $exitCode = [int]$exitNumber
    }

    $durationSec = 0.0
    $durationNumber = Get-NumberValue -Object $entry -Name 'durationSec'
    if ($null -ne $durationNumber) {
        $durationSec = [double]$durationNumber
    }

    $timeoutSec = 0
    $timeoutNumber = Get-NumberValue -Object $entry -Name 'timeoutSec'
    if ($null -ne $timeoutNumber) {
        $timeoutSec = [int]$timeoutNumber
    }

    $inputTokens = [long]0
    $inputNumber = Get-NumberValue -Object $entry -Name 'inputTokens'
    if ($null -ne $inputNumber) {
        $inputTokens = [long]$inputNumber
    }

    $outputTokens = [long]0
    $outputNumber = Get-NumberValue -Object $entry -Name 'outputTokens'
    if ($null -ne $outputNumber) {
        $outputTokens = [long]$outputNumber
    }

    $cacheReadTokens = [long]0
    $cacheNumber = Get-NumberValue -Object $entry -Name 'cacheReadTokens'
    if ($null -ne $cacheNumber) {
        $cacheReadTokens = [long]$cacheNumber
    }

    $record = [pscustomobject]@{
        Timestamp        = $timestamp
        SortTime         = Get-SortTime -Timestamp $timestamp
        Sequence         = $records.Count
        Event            = $eventName
        TaskKey          = (Get-TextValue -Object $entry -Name 'taskKey').Trim()
        Title            = Get-TextValue -Object $entry -Name 'title'
        Project          = Get-TextValue -Object $entry -Name 'project'
        Mode             = Get-TextValue -Object $entry -Name 'mode'
        Provider         = Get-TextValue -Object $entry -Name 'provider'
        Model            = Get-TextValue -Object $entry -Name 'model'
        ReasoningEffort  = Get-TextValue -Object $entry -Name 'reasoningEffort'
        TimeoutSec       = $timeoutSec
        ExitCode         = $exitCode
        DurationSec      = $durationSec
        InputTokens      = $inputTokens
        OutputTokens     = $outputTokens
        CacheReadTokens  = $cacheReadTokens
        FinalReason      = Get-TextValue -Object $entry -Name 'finalReason'
        RunDir           = Get-TextValue -Object $entry -Name 'runDir'
        RawLog           = Get-TextValue -Object $entry -Name 'rawLog'
        Escalated        = Test-TrueValue -Object $entry -Name 'escalated'
    }

    [void]$records.Add($record)
}

$runRecords = @($records | Where-Object { $_.Event -eq 'run' })
if ($runRecords.Count -eq 0) {
    if ($badLineCount -gt 0) {
        Write-Output ('[WARN] 已跳过 ' + $badLineCount + ' 行无法解析的账本记录')
    }
    Write-Output '[INFO] 尚无派发账本记录'
    exit 0
}

# ---------------------------------------------------------------- 汇总统计

$totalRuns = $runRecords.Count
$successCount = 0
$failureCount = 0
$escalatedCount = 0
$totalDuration = 0.0
$totalInput = [long]0
$totalOutput = [long]0
$totalCache = [long]0

foreach ($record in $runRecords) {
    if ($record.ExitCode -eq 0) {
        $successCount = $successCount + 1
    } else {
        $failureCount = $failureCount + 1
    }
    if ($record.Escalated -eq $true) {
        $escalatedCount = $escalatedCount + 1
    }
    $totalDuration = $totalDuration + [double]$record.DurationSec
    $totalInput = $totalInput + [long]$record.InputTokens
    $totalOutput = $totalOutput + [long]$record.OutputTokens
    $totalCache = $totalCache + [long]$record.CacheReadTokens
}

$cacheRatio = 0.0
$cacheBase = $totalInput + $totalCache
if ($cacheBase -gt 0) {
    $cacheRatio = (100.0 * [double]$totalCache) / [double]$cacheBase
}

# 展示顺序按 timestamp 倒序；同一时间按账本先后倒序。熔断统计仍用账本追加顺序。
$runRecordsByTime = @($runRecords | Sort-Object -Property SortTime, Sequence -Descending)
$escalatedRecords = @($runRecordsByTime | Where-Object { $_.Escalated -eq $true })

# 最近任务：按时间倒序取最近 $Last 条。
$recentLimit = [Math]::Min($Last, $runRecordsByTime.Count)
$recentRecords = New-Object System.Collections.ArrayList
for ($i = 0; $i -lt $recentLimit; $i++) {
    [void]$recentRecords.Add($runRecordsByTime[$i])
}

# 熔断预警：逐任务键累计末尾连续失败；成功记录或 circuit-reset 归零。
$streaks = @{}
$lastFailures = @{}
foreach ($record in $records) {
    $taskKey = $record.TaskKey
    if ([string]::IsNullOrWhiteSpace($taskKey)) {
        $taskKey = '(未命名任务)'
    }

    if ($record.Event -eq 'circuit-reset') {
        $streaks[$taskKey] = 0
        $lastFailures.Remove($taskKey)
        continue
    }
    if ($record.Event -ne 'run') {
        continue
    }

    if ($record.ExitCode -eq 0) {
        $streaks[$taskKey] = 0
        $lastFailures.Remove($taskKey)
    } else {
        $current = 0
        if ($streaks.ContainsKey($taskKey)) {
            $current = [int]$streaks[$taskKey]
        }
        $streaks[$taskKey] = $current + 1
        $lastFailures[$taskKey] = $record
    }
}

$circuitWarnings = New-Object System.Collections.ArrayList
foreach ($taskKey in @($streaks.Keys)) {
    $count = [int]$streaks[$taskKey]
    if ($count -lt $MaxConsecutiveFailures) {
        continue
    }

    $lastRecord = $lastFailures[$taskKey]
    $lastExit = '-'
    $lastTime = '-'
    if ($null -ne $lastRecord) {
        $lastExit = [string]$lastRecord.ExitCode
        $lastTime = Format-TimeText -Timestamp $lastRecord.Timestamp
    }

    $warning = [pscustomobject]@{
        TaskKey  = [string]$taskKey
        Count    = $count
        LastExit = $lastExit
        LastTime = $lastTime
    }
    [void]$circuitWarnings.Add($warning)
}
$circuitWarnings = @($circuitWarnings | Sort-Object -Property Count -Descending)

# 压缩接续建议。
$compactNeeded = $false
$compactReasons = New-Object System.Collections.ArrayList
if ($totalRuns -ge 5) {
    $compactNeeded = $true
    [void]$compactReasons.Add('派发次数 ' + $totalRuns + ' >= 5')
}
if ($totalOutput -ge 50000) {
    $compactNeeded = $true
    [void]$compactReasons.Add('累计 outputTokens ' + (Format-Number $totalOutput) + ' >= 50000')
}

# ---------------------------------------------------------------- 生成报告

$report = New-Object System.Collections.ArrayList
[void]$report.Add('# 派发账本汇总')
[void]$report.Add('')
[void]$report.Add('- 生成时间: ' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture))
[void]$report.Add('- 账本: `' + $ledgerFull + '`')
[void]$report.Add('- 统计区间: ' + $rangeLabel)
[void]$report.Add('- 有效 run 记录: ' + $totalRuns + ' 条；跳过坏行: ' + $badLineCount + ' 行')
if ($badLineCount -gt 0) {
    [void]$report.Add('- 告警: 账本中有 ' + $badLineCount + ' 行无法解析，已跳过且未计入统计。')
}
[void]$report.Add('')

[void]$report.Add('## 总览')
[void]$report.Add('')
[void]$report.Add('- 总派发次数: ' + $totalRuns + ' 次（成功 ' + $successCount + ' / 失败 ' + $failureCount + '）')
[void]$report.Add('- 二线升级: ' + $escalatedCount + ' 次')
[void]$report.Add('- 累计耗时: ' + (Format-Duration $totalDuration))
[void]$report.Add('- 总 Token(in / out / cache): ' + (Format-Number $totalInput) + ' / ' + (Format-Number $totalOutput) + ' / ' + (Format-Number $totalCache))
[void]$report.Add('- 缓存复用比: ' + (Format-Percent $cacheRatio) + '（cacheRead / (input + cacheRead)）')
[void]$report.Add('')

[void]$report.Add('## 最近任务明细')
[void]$report.Add('')
[void]$report.Add('展示最近 ' + $recentRecords.Count + ' 条（-Last ' + $Last + '，按时间倒序）。')
[void]$report.Add('')
[void]$report.Add('| 时间 | 任务 | 模型(档位) | 退出码 | 耗时 |')
[void]$report.Add('| --- | --- | --- | ---: | ---: |')
foreach ($record in $recentRecords) {
    $taskText = $record.Title
    if ([string]::IsNullOrWhiteSpace($taskText)) {
        $taskText = $record.TaskKey
    }
    if ([string]::IsNullOrWhiteSpace($taskText)) {
        $taskText = '-'
    }

    $modelText = $record.Model
    if ([string]::IsNullOrWhiteSpace($modelText)) {
        $modelText = '-'
    }
    if (-not [string]::IsNullOrWhiteSpace($record.ReasoningEffort)) {
        $modelText = $modelText + ' (' + $record.ReasoningEffort + ')'
    }

    $row = '| ' + (ConvertTo-MarkdownCell (Format-TimeText -Timestamp $record.Timestamp)) +
        ' | ' + (ConvertTo-MarkdownCell $taskText) +
        ' | ' + (ConvertTo-MarkdownCell $modelText) +
        ' | ' + (ConvertTo-MarkdownCell ([string]$record.ExitCode)) +
        ' | ' + (ConvertTo-MarkdownCell (Format-Duration $record.DurationSec)) + ' |'
    [void]$report.Add($row)
}
[void]$report.Add('')

[void]$report.Add('## 二线升级留痕')
[void]$report.Add('')
if ($escalatedRecords.Count -eq 0) {
    [void]$report.Add('无')
} else {
    [void]$report.Add('| 时间 | 任务 | Provider/Model | ReasoningEffort | TimeoutSec | 退出码 |')
    [void]$report.Add('| --- | --- | --- | --- | ---: | ---: |')
    foreach ($record in $escalatedRecords) {
        $taskText = $record.Title
        if ([string]::IsNullOrWhiteSpace($taskText)) {
            $taskText = $record.TaskKey
        }
        if ([string]::IsNullOrWhiteSpace($taskText)) {
            $taskText = '-'
        }

        $providerModel = $record.Provider
        if ([string]::IsNullOrWhiteSpace($providerModel)) {
            $providerModel = $record.Model
        } elseif (-not [string]::IsNullOrWhiteSpace($record.Model)) {
            $providerModel = $providerModel + '/' + $record.Model
        }
        if ([string]::IsNullOrWhiteSpace($providerModel)) {
            $providerModel = '-'
        }

        $effortText = $record.ReasoningEffort
        if ([string]::IsNullOrWhiteSpace($effortText)) {
            $effortText = '-'
        }
        $timeoutText = '-'
        if ($record.TimeoutSec -gt 0) {
            $timeoutText = [string]$record.TimeoutSec
        }

        $row = '| ' + (ConvertTo-MarkdownCell (Format-TimeText -Timestamp $record.Timestamp)) +
            ' | ' + (ConvertTo-MarkdownCell $taskText) +
            ' | ' + (ConvertTo-MarkdownCell $providerModel) +
            ' | ' + (ConvertTo-MarkdownCell $effortText) +
            ' | ' + (ConvertTo-MarkdownCell $timeoutText) +
            ' | ' + (ConvertTo-MarkdownCell ([string]$record.ExitCode)) + ' |'
        [void]$report.Add($row)
    }
}
[void]$report.Add('')

[void]$report.Add('## 熔断状态预警')
[void]$report.Add('')
if ($circuitWarnings.Count -eq 0) {
    [void]$report.Add('无')
} else {
    [void]$report.Add('| 任务键 | 连续失败 | 最近退出码 | 最近失败时间 |')
    [void]$report.Add('| --- | ---: | ---: | --- |')
    foreach ($warning in $circuitWarnings) {
        $row = '| ' + (ConvertTo-MarkdownCell $warning.TaskKey) +
            ' | ' + $warning.Count +
            ' | ' + (ConvertTo-MarkdownCell $warning.LastExit) +
            ' | ' + (ConvertTo-MarkdownCell $warning.LastTime) + ' |'
        [void]$report.Add($row)
    }
    [void]$report.Add('')
    [void]$report.Add('重置指引（先确认已拆小任务或升级模型，再逐项执行）：')
    foreach ($warning in $circuitWarnings) {
        $command = 'powershell -NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $PSScriptRoot 'dispatch-dsh.ps1') + '" -TaskKey "' + $warning.TaskKey + '" -ResetCircuit'
        [void]$report.Add('- `' + $warning.TaskKey + '`: `' + $command + '`')
    }
}
[void]$report.Add('')

[void]$report.Add('## 压缩接续建议')
[void]$report.Add('')
if ($compactNeeded) {
    [void]$report.Add('- 触发条件: ' + ($compactReasons -join '；'))
    [void]$report.Add('- 建议: 先更新 `.ai-memory/todo.md`，记录当前进度与待续任务；随后在主对话执行 `/compact` 释放上下文，再从 todo 接续。')
} else {
    [void]$report.Add('- 当前无需压缩接续：派发 ' + $totalRuns + ' 次（阈值 5）、累计 outputTokens ' + (Format-Number $totalOutput) + '（阈值 50000）。')
}

$markdown = ($report -join "`n") + "`n"

# ---------------------------------------------------------------- 落盘

if (-not $NoWrite) {
    try {
        $outParent = [System.IO.Path]::GetDirectoryName($outFull)
        if (-not [string]::IsNullOrEmpty($outParent)) {
            if (-not [System.IO.Directory]::Exists($outParent)) {
                [void][System.IO.Directory]::CreateDirectory($outParent)
            }
        }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($outFull, $markdown, $utf8NoBom)
    } catch {
        Write-Output ('[FAIL] 报告写入失败: ' + $_.Exception.Message)
        exit 1
    }
}

# ---------------------------------------------------------------- 终端摘要

$terminal = New-Object System.Collections.ArrayList
[void]$terminal.Add('[INFO] 派发账本汇总')
[void]$terminal.Add('  账本: ' + $ledgerFull)
[void]$terminal.Add('  区间: ' + $rangeLabel + ' | 有效 run: ' + $totalRuns + ' 条')
[void]$terminal.Add('  总览: 派发 ' + $totalRuns + ' | 成功 ' + $successCount + ' | 失败 ' + $failureCount + ' | 二线升级 ' + $escalatedCount)
[void]$terminal.Add('  合计: 耗时 ' + (Format-Duration $totalDuration) + ' | Token in/out/cache ' + (Format-Number $totalInput) + '/' + (Format-Number $totalOutput) + '/' + (Format-Number $totalCache) + ' | 缓存复用比 ' + (Format-Percent $cacheRatio))
if ($badLineCount -gt 0) {
    [void]$terminal.Add('  [WARN] 已跳过 ' + $badLineCount + ' 行无法解析的账本记录')
}
[void]$terminal.Add('')

$terminalDetailLimit = [Math]::Min(15, $recentRecords.Count)
[void]$terminal.Add('最近任务（倒序，终端显示 ' + $terminalDetailLimit + ' / ' + $recentRecords.Count + ' 条）:')
for ($i = 0; $i -lt $terminalDetailLimit; $i++) {
    $record = $recentRecords[$i]
    $taskText = $record.Title
    if ([string]::IsNullOrWhiteSpace($taskText)) {
        $taskText = $record.TaskKey
    }
    $modelText = $record.Model
    if ([string]::IsNullOrWhiteSpace($modelText)) {
        $modelText = '-'
    }
    if (-not [string]::IsNullOrWhiteSpace($record.ReasoningEffort)) {
        $modelText = $modelText + ' (' + $record.ReasoningEffort + ')'
    }
    $line = '  ' + (Format-TimeText -Timestamp $record.Timestamp -Short) +
        ' | ' + (ConvertTo-ConsoleText $taskText 36) +
        ' | ' + (ConvertTo-ConsoleText $modelText 42) +
        ' | exit ' + $record.ExitCode +
        ' | ' + (Format-Duration $record.DurationSec)
    [void]$terminal.Add($line)
}
if ($recentRecords.Count -gt $terminalDetailLimit) {
    [void]$terminal.Add('  ... 其余 ' + ($recentRecords.Count - $terminalDetailLimit) + ' 条见报告')
}
[void]$terminal.Add('')

if ($escalatedRecords.Count -eq 0) {
    [void]$terminal.Add('二线升级留痕: 无')
} else {
    [void]$terminal.Add('二线升级留痕（' + $escalatedRecords.Count + ' 条，倒序）:')
    $escalationLimit = [Math]::Min(3, $escalatedRecords.Count)
    for ($i = 0; $i -lt $escalationLimit; $i++) {
        $record = $escalatedRecords[$i]
        $taskText = $record.Title
        if ([string]::IsNullOrWhiteSpace($taskText)) {
            $taskText = $record.TaskKey
        }
        $providerModel = $record.Provider
        if ([string]::IsNullOrWhiteSpace($providerModel)) {
            $providerModel = $record.Model
        } elseif (-not [string]::IsNullOrWhiteSpace($record.Model)) {
            $providerModel = $providerModel + '/' + $record.Model
        }
        $line = '  ' + (Format-TimeText -Timestamp $record.Timestamp -Short) +
            ' | ' + (ConvertTo-ConsoleText $taskText 30) +
            ' | ' + (ConvertTo-ConsoleText $providerModel 36) +
            ' | ' + (ConvertTo-ConsoleText $record.ReasoningEffort 12) +
            ' | ' + $record.TimeoutSec + 's' +
            ' | exit ' + $record.ExitCode
        [void]$terminal.Add($line)
    }
    if ($escalatedRecords.Count -gt $escalationLimit) {
        [void]$terminal.Add('  ... 其余 ' + ($escalatedRecords.Count - $escalationLimit) + ' 条见报告')
    }
}
[void]$terminal.Add('')

if ($circuitWarnings.Count -eq 0) {
    [void]$terminal.Add('熔断预警: 无')
} else {
    [void]$terminal.Add('熔断预警（' + $circuitWarnings.Count + ' 个任务待处理）:')
    $circuitLimit = [Math]::Min(2, $circuitWarnings.Count)
    for ($i = 0; $i -lt $circuitLimit; $i++) {
        $warning = $circuitWarnings[$i]
        [void]$terminal.Add('  - ' + (ConvertTo-ConsoleText $warning.TaskKey 56) + ' 连续失败 ' + $warning.Count + ' 次（最近 exit ' + $warning.LastExit + '）')
        [void]$terminal.Add('    重置: powershell -NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $PSScriptRoot 'dispatch-dsh.ps1') + '" -TaskKey "' + $warning.TaskKey + '" -ResetCircuit')
    }
    if ($circuitWarnings.Count -gt $circuitLimit) {
        [void]$terminal.Add('  ... 其余 ' + ($circuitWarnings.Count - $circuitLimit) + ' 个任务见报告')
    }
}
[void]$terminal.Add('')

if ($compactNeeded) {
    [void]$terminal.Add('压缩接续: 建议先更新 .ai-memory/todo.md，再在主对话执行 /compact（' + ($compactReasons -join '；') + '）。')
} else {
    [void]$terminal.Add('压缩接续: 无需（派发 ' + $totalRuns + ' 次，outputTokens ' + (Format-Number $totalOutput) + '，未达 5 次 / 50000 阈值）。')
}
[void]$terminal.Add('')

if ($NoWrite) {
    [void]$terminal.Add('[INFO] -NoWrite：已跳过报告落盘')
} else {
    [void]$terminal.Add('[INFO] 报告已写入: ' + $outFull)
}

# 终端摘要硬上限 45 行；极端情况下截断中间内容并保留末行路径。
if ($terminal.Count -gt 45) {
    $trimmed = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt 43; $i++) {
        [void]$trimmed.Add($terminal[$i])
    }
    [void]$trimmed.Add('  ... 终端输出已截断，完整内容见报告。')
    [void]$trimmed.Add($terminal[$terminal.Count - 1])
    $terminal = $trimmed
}

foreach ($line in $terminal) {
    Write-Output $line
}

exit 0
