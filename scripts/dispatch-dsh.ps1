# dispatch-dsh.ps1
# 规范化看板派发脚本（Windows PowerShell 5.1 兼容）
# 默认先用同目录 validate-brief.ps1 校验任务书，再调用 run-dsh-watch.ps1 派发；
# -DryRun 只解析并打印配置与完整命令预览，不启动看板监听。

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$PromptFile,

    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$Title,

    [string]$WorkDir = (Get-Location).Path,

    [ValidateSet("read-only", "workspace-write")]
    [string]$Mode = "read-only",

    [string]$Project,

    [ValidateNotNullOrEmpty()]
    [string]$Provider = "magpie",

    [ValidateNotNullOrEmpty()]
    [string]$Model = "auto/deepseek-v4.1-flash",

    # 通道自动回退链：按序挑选与当前模型不同（网关清单非空时还须在清单内）的首个备选。
    [string[]]$FallbackModels = @('ai-feiyuapi/deepseek-v4.1-flash', 'auto/glm-5.3-flash'),

    # 关闭通道自动回退；失败退出码原样透传。
    [switch]$DisableFallback,

    [ValidateSet("off", "minimal", "low", "medium", "high", "xhigh", "max")]
    [string]$ReasoningEffort = "off",

    [ValidateRange(1, 2147483647)]
    [int]$TimeoutSec = 300,

    # 看板监听脚本；为空时先取环境变量 DSH_WATCH_SCRIPT，仍为空回退内置默认路径。
    [string]$WatchScript = "",

    [switch]$SkipValidate,

    [switch]$DryRun,

    # 指定后恢复全量透传调试行为；默认只输出精简回执与归档路径。
    [switch]$RawStream,

    # 归档根目录；为空时使用 <WorkDir>\output\runs，相对路径按当前目录解析。
    [string]$OutputRoot = "",

    # 派发账本任务键；为空时取任务书文件名（不含扩展名）小写。
    [string]$TaskKey = "",

    # 同一任务键连续失败达到该次数后自动熔断拒派。
    [ValidateRange(1, 10)]
    [int]$MaxConsecutiveFailures = 2,

    # 重置该任务键的熔断计数后继续派发。
    [switch]$ResetCircuit,

    # 本次派发跳过熔断门禁（不写重置记录）。
    [switch]$DisableCircuitBreaker,

    # 派发前跳过网关面板锁定模型校验（离线环境与桩测试用）。
    [switch]$SkipModelCheck,

    # 网关面板模型清单地址；默认取本机 Magpie 看板网关。
    [string]$ModelCheckUrl = "http://127.0.0.1:3425/v1/models"
)

$ErrorActionPreference = "Stop"

function Resolve-FullPath {
    param([string]$Path)

    if ([System.IO.Path]::IsPathRooted($Path)) {
        return [System.IO.Path]::GetFullPath($Path)
    }

    return [System.IO.Path]::GetFullPath((Join-Path (Get-Location).Path $Path))
}

function Get-ProjectName {
    param(
        [string]$ExplicitProject,
        [string]$WorkingDir
    )

    # 优先级 1：显式 -Project。
    if (-not [string]::IsNullOrWhiteSpace($ExplicitProject)) {
        return $ExplicitProject.Trim()
    }

    # 优先级 2：工作区 .dsh-project 首行，截断至 60 字。
    $anchorPath = Join-Path $WorkingDir ".dsh-project"
    if ([System.IO.File]::Exists($anchorPath)) {
        try {
            $raw = [System.IO.File]::ReadAllText($anchorPath, [System.Text.Encoding]::UTF8)
            $raw = $raw.TrimStart([char]0xFEFF)
            $anchorLines = @($raw -split '\r\n|\n|\r')

            if ($anchorLines.Count -gt 0) {
                $firstLine = $anchorLines[0].Trim()
                if (-not [string]::IsNullOrWhiteSpace($firstLine)) {
                    if ($firstLine.Length -gt 60) {
                        $firstLine = $firstLine.Substring(0, 60)
                    }
                    return $firstLine
                }
            }
        } catch {
            # 锚点不可读时退回目录名，不因此阻断派发。
        }
    }

    # 优先级 3：WorkDir 末段目录名。
    $parts = @($WorkingDir -split '[\\/]+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($parts.Count -gt 0) {
        return $parts[$parts.Count - 1]
    }

    return $WorkingDir
}

function Format-CommandArg {
    param([string]$Value)

    if ($null -eq $Value) {
        return '""'
    }
    if ($Value.Length -eq 0) {
        return '""'
    }
    if ($Value -match '[\s"]') {
        return '"' + ($Value -replace '"', '\"') + '"'
    }

    return $Value
}

# 基于基础参数序列生成「升级重跑」参数（替换指定开关的取值，保持其余参数顺序不变）。
function Get-RerunArgs {
    param(
        [string[]]$BaseArgs,
        [string]$Model,
        [string]$ReasoningEffort,
        [string]$TimeoutSec
    )

    $overrides = @{
        '-Model'           = $Model
        '-ReasoningEffort' = $ReasoningEffort
        '-TimeoutSec'      = $TimeoutSec
    }

    $result = New-Object 'System.Collections.Generic.List[string]'
    $index = 0

    while ($index -lt $BaseArgs.Count) {
        $arg = [string]$BaseArgs[$index]
        $result.Add($arg)

        if ($overrides.ContainsKey($arg) -and (($index + 1) -lt $BaseArgs.Count)) {
            $result.Add([string]$overrides[$arg])
            $index = $index + 2
            continue
        }

        $index = $index + 1
    }

    return @($result)
}

# 从回退链中挑选首个可用备选：须不同于当前模型；网关清单非空时还须在清单内。
function Select-FallbackModel {
    param(
        [string]$CurrentModel,
        [string[]]$Candidates,
        [string[]]$PanelModelIds
    )

    foreach ($candidate in @($Candidates)) {
        if ([string]::IsNullOrWhiteSpace($candidate)) {
            continue
        }

        $name = $candidate.Trim()
        if ($name -eq $CurrentModel) {
            continue
        }
        if (($PanelModelIds.Count -gt 0) -and ($PanelModelIds -notcontains $name)) {
            continue
        }

        return $name
    }

    return $null
}

# 按二线升级判定同步 -Escalated 开关：先剔除旧值，再按需追加。
function Set-EscalatedArg {
    param(
        [string[]]$BaseArgs,
        [bool]$Enabled
    )

    $result = New-Object 'System.Collections.Generic.List[string]'
    foreach ($arg in @($BaseArgs)) {
        if ([string]$arg -eq '-Escalated') {
            continue
        }
        $result.Add([string]$arg)
    }
    if ($Enabled) {
        $result.Add('-Escalated')
    }

    return @($result)
}

# 把参数序列格式化为可直接复制的命令行。
function Format-CommandLine {
    param([string[]]$CommandArgs)

    $segments = @($CommandArgs | ForEach-Object { Format-CommandArg -Value ([string]$_) })
    return ($segments -join " ")
}

# 进程启动用：按 Windows 命令行规则转义反斜杠与双引号。
function Format-ProcessArg {
    param([string]$Value)

    if ($null -eq $Value) {
        return '""'
    }
    if ($Value.Length -eq 0) {
        return '""'
    }
    if ($Value -notmatch '[\s"]') {
        return $Value
    }

    $builder = New-Object System.Text.StringBuilder
    [void]$builder.Append('"')

    $backslashCount = 0
    foreach ($ch in $Value.ToCharArray()) {
        if ($ch -eq '\') {
            $backslashCount = $backslashCount + 1
            continue
        }

        if ($ch -eq '"') {
            [void]$builder.Append(('\' * (($backslashCount * 2) + 1)))
            [void]$builder.Append('"')
            $backslashCount = 0
        } else {
            if ($backslashCount -gt 0) {
                [void]$builder.Append(('\' * $backslashCount))
                $backslashCount = 0
            }
            [void]$builder.Append($ch)
        }
    }

    if ($backslashCount -gt 0) {
        [void]$builder.Append(('\' * ($backslashCount * 2)))
    }

    [void]$builder.Append('"')
    return $builder.ToString()
}

# 耗时统一显示为一位小数（不受区域小数分隔符影响）。
function Format-SecondsText {
    param([double]$Seconds)

    return $Seconds.ToString('0.0', [System.Globalization.CultureInfo]::InvariantCulture)
}

# 执行单次派发并取回退出码与输出文本：-RawStream 实时透传，默认重定向捕获 stderr/stdout。
function Invoke-DispatchAttempt {
    param(
        [string[]]$CommandArgs,
        [switch]$StreamRaw,
        [string]$WorkingDirectory
    )

    if ($StreamRaw) {
        $rawTimer = [System.Diagnostics.Stopwatch]::StartNew()
        $capturedLines = New-Object 'System.Collections.Generic.List[string]'
        & powershell.exe @CommandArgs | ForEach-Object {
            $lineText = [string]$_
            $capturedLines.Add($lineText)
            Write-Host $lineText
        }

        $rawExit = $LASTEXITCODE
        if ($null -eq $rawExit) {
            $rawExit = 0
        }
        $rawTimer.Stop()

        return [pscustomobject]@{
            ExitCode     = [int]$rawExit
            StdoutText   = (@($capturedLines) -join [Environment]::NewLine)
            StderrText   = ''
            DurationSec  = [math]::Round($rawTimer.Elapsed.TotalSeconds, 1)
            StartFailure = $null
        }
    }

    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = 'powershell.exe'
    $startInfo.Arguments = (($CommandArgs | ForEach-Object { Format-ProcessArg -Value ([string]$_) }) -join ' ')
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.CreateNoWindow = $true
    $startInfo.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $startInfo.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    if ([System.IO.Directory]::Exists($WorkingDirectory)) {
        $startInfo.WorkingDirectory = $WorkingDirectory
    }

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $startInfo

    $stdoutText = ''
    $stderrText = ''
    $exitCode = 1
    $startFailure = $null
    $processTimer = [System.Diagnostics.Stopwatch]::StartNew()

    try {
        if (-not $process.Start()) {
            throw '无法启动 powershell.exe。'
        }

        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()

        $process.WaitForExit()

        try {
            $stdoutText = $stdoutTask.Result
        } catch {
            $stdoutText = ''
        }
        try {
            $stderrText = $stderrTask.Result
        } catch {
            $stderrText = ''
        }

        $exitCode = $process.ExitCode
    } catch {
        $startFailure = $_.Exception.Message
    } finally {
        $processTimer.Stop()
        $process.Dispose()
    }

    return [pscustomobject]@{
        ExitCode     = [int]$exitCode
        StdoutText   = $stdoutText
        StderrText   = $stderrText
        DurationSec  = [math]::Round($processTimer.Elapsed.TotalSeconds, 1)
        StartFailure = $startFailure
    }
}

# 归档目录名片段：非法字符归一为连字符、空白压缩、截断至 40 字符。
function Get-SafeTitleSlug {
    param([string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return 'untitled'
    }

    $slug = $Value.Trim()
    foreach ($invalidChar in [System.IO.Path]::GetInvalidFileNameChars()) {
        $slug = $slug.Replace([string]$invalidChar, '-')
    }
    $slug = [regex]::Replace($slug, '\s+', '-')
    $slug = $slug.Trim([char[]]@('-', '.', '_'))

    if ([string]::IsNullOrWhiteSpace($slug)) {
        return 'untitled'
    }
    if ($slug.Length -gt 40) {
        $slug = $slug.Substring(0, 40)
    }

    return $slug
}

# 创建 <base>\<yyyyMMdd>\<HHmmss>-<slug> 归档目录；重名时追加 -01 起的两位序号。
function New-DispatchRunDirectory {
    param(
        [string]$BaseRoot,
        [string]$Title,
        [datetime]$Now
    )

    $dateRoot = Join-Path $BaseRoot $Now.ToString('yyyyMMdd')
    [void][System.IO.Directory]::CreateDirectory($dateRoot)

    $slug = Get-SafeTitleSlug -Value $Title
    $timePart = $Now.ToString('HHmmss')

    for ($sequence = 0; $sequence -lt 100; $sequence++) {
        $name = $timePart + '-' + $slug
        if ($sequence -gt 0) {
            $name = $name + '-' + $sequence.ToString('00')
        }

        $candidate = Join-Path $dateRoot $name
        if (-not [System.IO.Directory]::Exists($candidate)) {
            [void][System.IO.Directory]::CreateDirectory($candidate)
            return $candidate
        }
    }

    throw "无法创建归档目录：同名目录数量超过 100。"
}

# 从 usage 对象按候选字段名读取整数值；不存在时返回 $null。
function Get-UsageNumber {
    param(
        [object]$Usage,
        [string[]]$Names
    )

    if ($null -eq $Usage) {
        return $null
    }

    foreach ($name in $Names) {
        $property = $Usage.PSObject.Properties[$name]
        if ($null -eq $property) {
            continue
        }
        if ($null -eq $property.Value) {
            continue
        }

        $parsed = [long]0
        if ([long]::TryParse([string]$property.Value, [ref]$parsed)) {
            return $parsed
        }
    }

    return $null
}

# 兜底回执：≤40 行原样输出；>40 行输出前 10 行 + 省略提示 + 后 25 行。
function Get-ReceiptFallbackText {
    param([string]$Text)

    if ([string]::IsNullOrEmpty($Text)) {
        return ''
    }

    $lines = @($Text -split '\r\n|\n|\r')
    $endIndex = $lines.Count
    while (($endIndex -gt 0) -and [string]::IsNullOrWhiteSpace($lines[$endIndex - 1])) {
        $endIndex = $endIndex - 1
    }

    if ($endIndex -le 0) {
        return ''
    }

    if ($endIndex -le 40) {
        return (@($lines[0..($endIndex - 1)]) -join [Environment]::NewLine)
    }

    $headLines = @($lines[0..9])
    $tailLines = @($lines[($endIndex - 25)..($endIndex - 1)])
    $omitted = $endIndex - 40
    $merged = @($headLines) + @("[... 已省略 " + $omitted + " 行 ...]") + @($tailLines)
    return ($merged -join [Environment]::NewLine)
}

# 空回执兜底：优先抽取含错误关键字的行，否则取末尾，最多 15 行非空文本。
function Get-ErrorTailText {
    param(
        [string]$Text,
        [int]$MaxLines = 15
    )

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return ''
    }

    $allLines = New-Object 'System.Collections.Generic.List[string]'
    foreach ($line in @($Text -split '\r\n|\n|\r')) {
        $trimmed = $line.Trim()
        if ($trimmed.Length -gt 0) {
            $allLines.Add($trimmed)
        }
    }

    if ($allLines.Count -eq 0) {
        return ''
    }
    if ($MaxLines -lt 1) {
        $MaxLines = 1
    }

    $errorLines = New-Object 'System.Collections.Generic.List[string]'
    foreach ($trimmed in $allLines) {
        if ($trimmed -match '(?i)error|exception|failed|timeout|错误|失败|异常|超时') {
            $errorLines.Add($trimmed)
        }
    }

    if ($errorLines.Count -gt 0) {
        $source = $errorLines
    } else {
        $source = $allLines
    }

    $startIndex = $source.Count - $MaxLines
    if ($startIndex -lt 0) {
        $startIndex = 0
    }

    return (@($source.GetRange($startIndex, $source.Count - $startIndex)) -join [Environment]::NewLine)
}

# 归档根目录解析：空值取 <WorkDir>\output\runs，相对路径按当前目录解析。
function Resolve-ArchiveBase {
    param(
        [string]$OutputRoot,
        [string]$WorkingDir
    )

    if ([string]::IsNullOrWhiteSpace($OutputRoot)) {
        return (Join-Path $WorkingDir 'output\runs')
    }
    if ([System.IO.Path]::IsPathRooted($OutputRoot)) {
        return [System.IO.Path]::GetFullPath($OutputRoot)
    }

    return [System.IO.Path]::GetFullPath((Join-Path (Get-Location).Path $OutputRoot))
}

# 向 runs.jsonl 追加单行压缩 JSON（UTF-8 无 BOM）。
function Add-DispatchLedgerRecord {
    param(
        [string]$LedgerPath,
        [object]$Record
    )

    $json = $Record | ConvertTo-Json -Compress -Depth 4
    $directory = [System.IO.Path]::GetDirectoryName($LedgerPath)
    if (-not [string]::IsNullOrWhiteSpace($directory)) {
        if (-not [System.IO.Directory]::Exists($directory)) {
            [void][System.IO.Directory]::CreateDirectory($directory)
        }
    }

    $ledgerEncoding = New-Object System.Text.UTF8Encoding($false)
    $payload = $ledgerEncoding.GetBytes($json + [Environment]::NewLine)

    # 独占追加 + 轻量重试：FileShare.None 防止并发多路追加行交错，IO 冲突时退避 50-150ms 重试。
    $maxAttempts = 5
    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        $stream = $null
        try {
            $stream = New-Object System.IO.FileStream($LedgerPath, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            $stream.Write($payload, 0, $payload.Length)
            $stream.Flush()
            $stream.Dispose()
            $stream = $null
            return
        } catch [System.IO.IOException] {
            if ($null -ne $stream) {
                try { $stream.Dispose() } catch { }
                $stream = $null
            }
            if ($attempt -ge $maxAttempts) {
                throw
            }
            Start-Sleep -Milliseconds (Get-Random -Minimum 50 -Maximum 151)
        } finally {
            if ($null -ne $stream) {
                try { $stream.Dispose() } catch { }
            }
        }
    }
}

# ---- 0. 看板监听脚本解析：显式参数 > 环境变量 DSH_WATCH_SCRIPT > 内置默认路径 ----
if ([string]::IsNullOrWhiteSpace($WatchScript)) {
    $WatchScript = [string]$env:DSH_WATCH_SCRIPT
}
if ([string]::IsNullOrWhiteSpace($WatchScript)) {
    $WatchScript = 'd:\Workspaces\03-桌面与效率工具\tools\dsh-flight-recorder\run-dsh-watch.ps1'
}

try {
    $promptPath = Resolve-FullPath -Path $PromptFile
    $workPath = Resolve-FullPath -Path $WorkDir
    $watchPath = Resolve-FullPath -Path $WatchScript
} catch {
    Write-Output "[FAIL] 派发参数路径解析失败，已中止。"
    Write-Output ("  [FAIL] " + $_.Exception.Message)
    exit 2
}

# ---- 1. 默认先做任务书校验 ----
$validateLabel = "已跳过（-SkipValidate）"
if (-not $SkipValidate) {
    $validatorPath = Join-Path $PSScriptRoot "validate-brief.ps1"
    if (-not [System.IO.File]::Exists($validatorPath)) {
        Write-Output ("[FAIL] 未找到同目录校验脚本: " + $validatorPath)
        exit 2
    }

    Write-Output ("[INFO] 校验任务书: " + $promptPath + "（Mode=" + $Mode + "）")
    $validatorArgs = @(
        "-NoProfile",
        "-ExecutionPolicy", "Bypass",
        "-File", $validatorPath,
        "-PromptFile", $promptPath,
        "-Mode", $Mode
    )

    & powershell.exe @validatorArgs
    $validateExit = $LASTEXITCODE
    if ($null -eq $validateExit) {
        $validateExit = 0
    }

    if ($validateExit -ne 0) {
        Write-Output ("[FAIL] 任务书校验未通过（exit " + $validateExit + "），已中止派发。")
        exit $validateExit
    }

    $validateLabel = "已执行并通过"
    Write-Output "[PASS] 任务书校验通过。"
}

# ---- 2. 解析项目名 ----
$projectName = Get-ProjectName -ExplicitProject $Project -WorkingDir $workPath

# 有效任务键：未显式指定时取任务书文件名，最终统一转小写，保证同一任务稳定命中同一熔断计数。
$effectiveTaskKey = $TaskKey.Trim()
if ([string]::IsNullOrWhiteSpace($effectiveTaskKey)) {
    $effectiveTaskKey = [System.IO.Path]::GetFileNameWithoutExtension($promptPath)
    if ([string]::IsNullOrWhiteSpace($effectiveTaskKey)) {
        $effectiveTaskKey = 'untitled'
    }
}
$effectiveTaskKey = $effectiveTaskKey.Trim().ToLowerInvariant()

# 二线升级标记：非 off 推理档位或非 flash 模型即视为已升级。
$escalatedFlag = (($ReasoningEffort -ne 'off') -or ($Model -notlike '*flash*'))

# ---- 3. 组装派发命令（预览与实际调用共用同一参数序列）----
$watchArgs = @(
    "-NoProfile",
    "-ExecutionPolicy", "Bypass",
    "-File", $watchPath,
    "-PromptFile", $promptPath,
    "-Title", $Title,
    "-WorkDir", $workPath,
    "-Mode", $Mode,
    "-Project", $projectName,
    "-Provider", $Provider,
    "-Model", $Model,
    "-ReasoningEffort", $ReasoningEffort,
    "-TimeoutSec", [string]$TimeoutSec
)

# 透传二线升级标记与任务键：看板脚本据此标注二线升级并复用同一熔断计数。
if ($escalatedFlag) {
    $watchArgs += "-Escalated"
}
if (-not [string]::IsNullOrWhiteSpace($effectiveTaskKey)) {
    $watchArgs += @("-TaskKey", $effectiveTaskKey)
}

$previewArgs = @("powershell.exe") + $watchArgs

# ---- 4. DryRun：只打印配置与命令预览，不调用看板脚本 ----
if ($DryRun) {
    Write-Output "[DRYRUN] 配置解析完成，未调用 run-dsh-watch.ps1。"
    Write-Output ("  PromptFile       : " + $promptPath)
    Write-Output ("  Title            : " + $Title)
    Write-Output ("  WorkDir          : " + $workPath)
    Write-Output ("  Mode             : " + $Mode)
    Write-Output ("  Project          : " + $projectName)
    Write-Output ("  TaskKey          : " + $effectiveTaskKey)
    Write-Output ("  MaxFailures      : " + $MaxConsecutiveFailures)
    Write-Output ("  Provider         : " + $Provider)
    Write-Output ("  Model            : " + $Model)
    Write-Output ("  ReasoningEffort  : " + $ReasoningEffort)
    Write-Output ("  TimeoutSec       : " + $TimeoutSec)
    Write-Output ("  WatchScript      : " + $watchPath)
    Write-Output ("  Validate         : " + $validateLabel)
    Write-Output ""
    Write-Output "完整派发命令预览:"
    Write-Output ("  " + (($previewArgs | ForEach-Object { Format-CommandArg -Value ([string]$_) }) -join " "))
    Write-Output ""
    Write-Output "[DRYRUN] exit 0"
    exit 0
}

# ---- 5. 派发账本与两败自动熔断门禁 ----
try {
    $archiveBase = Resolve-ArchiveBase -OutputRoot $OutputRoot -WorkingDir $workPath
} catch {
    Write-Output ("[FAIL] 归档根目录解析失败，已中止派发: " + $_.Exception.Message)
    exit 2
}

$ledgerPath = Join-Path $archiveBase 'runs.jsonl'

if ($ResetCircuit) {
    try {
        $resetRecord = [ordered]@{
            timestamp = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz', [System.Globalization.CultureInfo]::InvariantCulture)
            event     = 'circuit-reset'
            taskKey   = $effectiveTaskKey
            exitCode  = 0
        }
        Add-DispatchLedgerRecord -LedgerPath $ledgerPath -Record $resetRecord
    } catch {
        Write-Output ("[FAIL] 熔断重置记录写入失败，已中止派发: " + $_.Exception.Message)
        exit 2
    }
    Write-Output ("[INFO] 已重置任务熔断计数: " + $effectiveTaskKey)
}

if ($DisableCircuitBreaker) {
    Write-Output "[INFO] 已跳过熔断门禁（-DisableCircuitBreaker）。"
} else {
    $failStreak = 0
    $lastFailExit = $null
    $lastFailModel = ''
    $lastFailLog = ''

    # 从账本末尾倒序统计同任务键的连续非零退出；遇到成功记录或重置记录立即停止。
    if ([System.IO.File]::Exists($ledgerPath)) {
        try {
            $ledgerLines = [System.IO.File]::ReadAllLines($ledgerPath, [System.Text.Encoding]::UTF8)
        } catch {
            $ledgerLines = @()
            Write-Output ("[WARN] 派发账本读取失败，已跳过熔断检查: " + $_.Exception.Message)
        }

        for ($lineIndex = ($ledgerLines.Count - 1); $lineIndex -ge 0; $lineIndex--) {
            $ledgerLine = $ledgerLines[$lineIndex].Trim()
            if ($ledgerLine.Length -eq 0) {
                continue
            }

            $ledgerEntry = $null
            try {
                $ledgerEntry = $ledgerLine | ConvertFrom-Json
            } catch {
                continue
            }
            if ($null -eq $ledgerEntry) {
                continue
            }

            $entryKey = ''
            $keyProperty = $ledgerEntry.PSObject.Properties['taskKey']
            if ($null -ne $keyProperty) {
                $entryKey = [string]$keyProperty.Value
            }
            # 历史账本可能写入大写任务键，比对同样规范化为小写，避免大小写不同导致漏判。
            if ($entryKey.Trim().ToLowerInvariant() -ne $effectiveTaskKey) {
                continue
            }

            $entryEvent = ''
            $eventProperty = $ledgerEntry.PSObject.Properties['event']
            if ($null -ne $eventProperty) {
                $entryEvent = [string]$eventProperty.Value
            }
            if ($entryEvent -eq 'circuit-reset') {
                break
            }
            if ($entryEvent -ne 'run') {
                continue
            }

            $entryExit = 0
            $exitProperty = $ledgerEntry.PSObject.Properties['exitCode']
            if (($null -ne $exitProperty) -and ($null -ne $exitProperty.Value)) {
                $entryExit = [int]$exitProperty.Value
            }
            if ($entryExit -eq 0) {
                break
            }

            $failStreak = $failStreak + 1
            if ($null -eq $lastFailExit) {
                $lastFailExit = $entryExit
                $modelProperty = $ledgerEntry.PSObject.Properties['model']
                if ($null -ne $modelProperty) {
                    $lastFailModel = [string]$modelProperty.Value
                }
                $rawLogProperty = $ledgerEntry.PSObject.Properties['rawLog']
                if ($null -ne $rawLogProperty) {
                    $lastFailLog = [string]$rawLogProperty.Value
                }
            }
        }
    }

    if ($failStreak -ge $MaxConsecutiveFailures) {
        $lastFailLogText = $lastFailLog
        if ([string]::IsNullOrWhiteSpace($lastFailLogText)) {
            $lastFailLogText = '(该记录无归档日志)'
        }

        Write-Output ("[CIRCUIT-OPEN] 任务 (" + $effectiveTaskKey + ") 已连续失败 " + $failStreak + " 次，触发自动熔断。")
        Write-Output ("  最近一次失败: exitCode=" + $lastFailExit + " model=" + $lastFailModel)
        Write-Output ("  完整日志: " + $lastFailLogText)
        Write-Output ("  账本文件: " + $ledgerPath)
        Write-Output '  请先拆小任务或升级模型，确认后加 `-ResetCircuit` 重派。'
        exit 126
    }
}

# ---- 6. 实际派发：先确认看板脚本存在，再调用并透传退出码 ----
if (-not [System.IO.File]::Exists($watchPath)) {
    Write-Output ("[FAIL] 看板监听脚本不存在: " + $watchPath)
    Write-Output '  请用 -WatchScript <路径> 显式指定，或设置环境变量 DSH_WATCH_SCRIPT 指向 run-dsh-watch.ps1。'
    exit 2
}

# ---- 6.1 派发前网关面板锁定模型校验：面板可达且清单非空时，-Model 必须在清单内 ----
$panelModelIds = @()
if (-not $SkipModelCheck) {
    $panelModelIds = @()

    try {
        $panelResponse = Invoke-RestMethod -Uri $ModelCheckUrl -TimeoutSec 2 -ErrorAction Stop
        if ($null -ne $panelResponse) {
            foreach ($panelItem in @($panelResponse.data)) {
                if ($null -eq $panelItem) {
                    continue
                }

                $panelIdProperty = $panelItem.PSObject.Properties['id']
                if ($null -eq $panelIdProperty) {
                    continue
                }

                $panelId = [string]$panelIdProperty.Value
                if (-not [string]::IsNullOrWhiteSpace($panelId)) {
                    $panelModelIds = $panelModelIds + $panelId
                }
            }
        }
    } catch {
        # 网关不可达：降级放行，避免离线测试与本地无网关场景被阻断。
        $panelModelIds = @()
        Write-Output ("[WARN] 网关模型面板不可达，跳过锁定模型校验: " + $_.Exception.Message)
    }

    if ($panelModelIds.Count -gt 0) {
        if ($panelModelIds -notcontains $Model) {
            Write-Output ("[FAIL] 模型不在面板锁定列表内: " + $Model)
            Write-Output ("  当前可用模型: " + ($panelModelIds -join ', '))
            exit 53
        }

        Write-Output ("[INFO] 面板锁定模型校验通过: " + $Model)
    }
}

Write-Output ("[INFO] 派发看板任务: " + $Title)
Write-Output ("[INFO] Project=" + $projectName + " Mode=" + $Mode + " Provider=" + $Provider + " Model=" + $Model + " ReasoningEffort=" + $ReasoningEffort + " TimeoutSec=" + $TimeoutSec)

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

# 账本记录用的执行结果变量（正常模式与 -RawStream 分支共用）。
$runStartedAt = Get-Date
$runDurationSec = 0.0
$recordRunDir = ''
$recordRawLog = ''
$finalReason = ''
$tokenInput = [long]0
$tokenOutput = [long]0
$tokenCache = [long]0
$hasTokenUsage = $false

# 实际生效模型与回退留痕：回退后账本按最终模型与回退标记记账。
$effectiveModel = $Model
$fallbackFromModel = ''
$fallbackApplied = $false

$runDir = ''
$rawLogPath = ''
$receiptPath = ''

if (-not $RawStream) {
    # 默认：先建归档目录并留存任务书副本，再重定向执行、原始日志落盘、NDJSON 蒸馏回执。
    try {
        $runDir = New-DispatchRunDirectory -BaseRoot $archiveBase -Title $Title -Now (Get-Date)
    } catch {
        Write-Output ("[FAIL] 归档目录创建失败: " + $_.Exception.Message)
        exit 2
    }

    $rawLogPath = Join-Path $runDir 'raw.log'
    $receiptPath = Join-Path $runDir 'receipt.md'

    try {
        [System.IO.File]::Copy($promptPath, (Join-Path $runDir 'brief.md'), $true)
    } catch {
        Write-Output ("[WARN] brief.md 归档失败: " + $_.Exception.Message)
    }
}

# 单次派发 + 通道自动回退：未禁用且退出码属于通道类故障（53/124/125）时按序回退并重跑一次。
$attemptResult = $null
$maxAttempts = 2
for ($attemptIndex = 1; $attemptIndex -le $maxAttempts; $attemptIndex++) {
    $attemptResult = Invoke-DispatchAttempt -CommandArgs $watchArgs -StreamRaw:$RawStream -WorkingDirectory $workPath

    if ($null -ne $attemptResult.StartFailure) {
        Write-Output ("[FAIL] 看板监听进程执行失败: " + $attemptResult.StartFailure)
        exit 2
    }

    $exitCode = [int]$attemptResult.ExitCode

    if ($RawStream) {
        Write-Output ("[INFO] 耗时: " + (Format-SecondsText -Seconds $attemptResult.DurationSec) + "s")
        Write-Output ("[INFO] run-dsh-watch.ps1 退出码: " + $exitCode)
    }

    if ($DisableFallback -or ($attemptIndex -ge $maxAttempts) -or ($exitCode -notin @(53, 124, 125))) {
        break
    }

    $nextModel = Select-FallbackModel -CurrentModel $effectiveModel -Candidates $FallbackModels -PanelModelIds $panelModelIds
    if ([string]::IsNullOrWhiteSpace($nextModel)) {
        break
    }

    Write-Output ("[WARN] 通道 " + $effectiveModel + " 返回 exit " + $exitCode + "，自动回退至备选通道: " + $nextModel)
    $fallbackFromModel = $effectiveModel
    $effectiveModel = $nextModel
    $fallbackApplied = $true

    # 重跑参数同步替换 -Model，并按新模型刷新二线升级标记与 -Escalated 开关。
    $watchArgs = @(Get-RerunArgs -BaseArgs $watchArgs -Model $effectiveModel -ReasoningEffort $ReasoningEffort -TimeoutSec ([string]$TimeoutSec))
    $escalatedFlag = (($ReasoningEffort -ne 'off') -or ($effectiveModel -notlike '*flash*'))
    $watchArgs = @(Set-EscalatedArg -BaseArgs $watchArgs -Enabled $escalatedFlag)
}

$runDurationSec = [double]$attemptResult.DurationSec

if ($RawStream) {
    # -RawStream：输出已在单次执行内实时透传，此处仅保留账本留痕。
} else {
    $stdoutText = [string]$attemptResult.StdoutText
    $stderrText = [string]$attemptResult.StderrText

    # 原始日志：stdout 全量 + 非空 stderr（加标记区分）。
    if ([string]::IsNullOrWhiteSpace($stderrText)) {
        $rawLogText = $stdoutText
    } elseif ([string]::IsNullOrEmpty($stdoutText)) {
        $rawLogText = $stderrText
    } else {
        $rawLogText = $stdoutText.TrimEnd() + [Environment]::NewLine + '[STDERR]' + [Environment]::NewLine + $stderrText
    }

    try {
        [System.IO.File]::WriteAllText($rawLogPath, $rawLogText, $utf8NoBom)
    } catch {
        Write-Output ("[WARN] raw.log 写入失败: " + $_.Exception.Message)
    }

    # NDJSON 蒸馏：取末条 final.text 作回执，累计 usage 中的 token 统计。
    $finalText = $null
    $tokenInput = [long]0
    $tokenOutput = [long]0
    $tokenCache = [long]0
    $hasTokenUsage = $false

    foreach ($line in @($stdoutText -split '\r\n|\n|\r')) {
        $trimmedLine = $line.Trim()
        if (-not $trimmedLine.StartsWith('{')) {
            continue
        }

        try {
            $event = $trimmedLine | ConvertFrom-Json
        } catch {
            continue
        }
        if ($null -eq $event) {
            continue
        }

        $typeProperty = $event.PSObject.Properties['type']
        $textProperty = $event.PSObject.Properties['text']
        if (($null -ne $typeProperty) -and (([string]$typeProperty.Value) -eq 'final')) {
            if (($null -ne $textProperty) -and ($null -ne $textProperty.Value)) {
                $finalText = [string]$textProperty.Value
            }
            $reasonProperty = $event.PSObject.Properties['reason']
            if (($null -ne $reasonProperty) -and ($null -ne $reasonProperty.Value)) {
                # reason 可能是纯字符串，也可能是 @{kind='completed'} 这类对象：优先取 kind 属性。
                $reasonValue = $reasonProperty.Value
                $kindProperty = $null
                if ($null -ne $reasonValue.PSObject) {
                    $kindProperty = $reasonValue.PSObject.Properties['kind']
                }
                if (($null -ne $kindProperty) -and ($null -ne $kindProperty.Value)) {
                    $finalReason = [string]$kindProperty.Value
                } else {
                    $finalReason = [string]$reasonValue
                }
            }
        }

        $usageProperty = $event.PSObject.Properties['usage']
        if (($null -eq $usageProperty) -or ($null -eq $usageProperty.Value)) {
            continue
        }

        $usage = $usageProperty.Value
        $inputValue = Get-UsageNumber -Usage $usage -Names @('inputTokens', 'input_tokens')
        $outputValue = Get-UsageNumber -Usage $usage -Names @('outputTokens', 'output_tokens')
        $cacheValue = Get-UsageNumber -Usage $usage -Names @('cacheReadTokens', 'cacheReadInputTokens', 'cache_read_input_tokens', 'cache_read_tokens')

        if ($null -ne $inputValue) {
            $tokenInput = $tokenInput + [long]$inputValue
            $hasTokenUsage = $true
        }
        if ($null -ne $outputValue) {
            $tokenOutput = $tokenOutput + [long]$outputValue
            $hasTokenUsage = $true
        }
        if ($null -ne $cacheValue) {
            $tokenCache = $tokenCache + [long]$cacheValue
            $hasTokenUsage = $true
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($finalText)) {
        $receiptText = $finalText
    } elseif ($exitCode -ne 0) {
        # 空回执兜底：max-tokens 给出明确诊断，其余从原始输出抽取错误行/末尾行。
        if ($finalReason -eq 'max-tokens') {
            Write-Output "[DIAG] DSH 触发单步输出上限 (max-tokens)，请拆小任务或明确实现细节后重派。"
        }

        $receiptText = Get-ErrorTailText -Text $rawLogText -MaxLines 15
        if ([string]::IsNullOrWhiteSpace($receiptText)) {
            $receiptText = Get-ReceiptFallbackText -Text $stdoutText
        }
        if ([string]::IsNullOrWhiteSpace($receiptText)) {
            $receiptText = "[DIAG] 未捕获到任何有效输出（exit " + $exitCode + "），请查看完整日志: " + $rawLogPath
        }
    } else {
        # 非 NDJSON（或桩脚本短输出）时用合并文本兜底，超长时安全截断。
        $receiptText = Get-ReceiptFallbackText -Text $stdoutText
    }

    try {
        [System.IO.File]::WriteAllText($receiptPath, $receiptText, $utf8NoBom)
    } catch {
        Write-Output ("[WARN] receipt.md 写入失败: " + $_.Exception.Message)
    }

    $recordRunDir = $runDir
    $recordRawLog = $rawLogPath

    $rawLogBytes = 0
    if ([System.IO.File]::Exists($rawLogPath)) {
        $rawLogBytes = (New-Object System.IO.FileInfo($rawLogPath)).Length
    }

    Write-Output ("[INFO] 归档目录: " + $runDir)
    Write-Output ("[INFO] 完整日志: " + $rawLogPath + " (" + $rawLogBytes + " B)")

    $elapsedText = Format-SecondsText -Seconds ([double]$attemptResult.DurationSec)
    if ($hasTokenUsage) {
        Write-Output ("[INFO] 耗时: " + $elapsedText + "s | Token: in=" + $tokenInput + " out=" + $tokenOutput + " cache=" + $tokenCache)
    } else {
        Write-Output ("[INFO] 耗时: " + $elapsedText + "s")
    }

    Write-Output "--- DSH 精简回执 ---"
    if (-not [string]::IsNullOrEmpty($receiptText)) {
        Write-Output $receiptText
    } else {
        Write-Output "[DIAG] 本次任务未返回任何回执内容。"
    }

    Write-Output ("[INFO] run-dsh-watch.ps1 退出码: " + $exitCode)
}

# ---- 7. 派发账本留痕：每次真实执行（非 -DryRun）追加一条单行 JSON ----
$ledgerRecord = [ordered]@{
    timestamp       = $runStartedAt.ToString('yyyy-MM-ddTHH:mm:sszzz', [System.Globalization.CultureInfo]::InvariantCulture)
    event           = 'run'
    taskKey         = $effectiveTaskKey
    title           = $Title
    project         = $projectName
    mode            = $Mode
    provider        = $Provider
    model           = $effectiveModel
    reasoningEffort = $ReasoningEffort
    timeoutSec      = $TimeoutSec
    exitCode        = [int]$exitCode
    durationSec     = $runDurationSec
    inputTokens     = [long]$tokenInput
    outputTokens    = [long]$tokenOutput
    cacheReadTokens = [long]$tokenCache
    finalReason     = $finalReason
    runDir          = $recordRunDir
    rawLog          = $recordRawLog
    escalated       = $escalatedFlag
    fallback        = $fallbackApplied
    fallbackFrom    = $fallbackFromModel
}

try {
    Add-DispatchLedgerRecord -LedgerPath $ledgerPath -Record $ledgerRecord
} catch {
    Write-Output ("[WARN] 派发账本写入失败（不影响本次退出码）: " + $_.Exception.Message)
}

# ---- 8. 非零退出码中文诊断：解释原因并给出可复制的升级重跑提示（退出码原样透传）----
if ($exitCode -ne 0) {
    $upgradeArgs = Get-RerunArgs -BaseArgs $previewArgs -Model "codex/gpt-6-luna" -ReasoningEffort "low" -TimeoutSec "600"
    $upgradePreview = Format-CommandLine -CommandArgs $upgradeArgs

    switch ($exitCode) {
        53 {
            Write-Output "[DIAG] Magpie 本地网关 (127.0.0.1:3425) 未启动、不可达或模型未列出，请先检查网关状态。"
        }
        125 {
            Write-Output "[DIAG] 触发 DSH 思考超时熔断 (exit 125)。建议将任务拆小，或升级二线模型重跑："
            Write-Output ("  " + $upgradePreview)
        }
        124 {
            Write-Output "[DIAG] 触发 DSH 静默超时 (exit 124)。建议检查任务是否存在交互阻塞或扩大超时，升级重跑参考："
            Write-Output ("  " + $upgradePreview)
        }
        127 {
            Write-Output "[DIAG] 未找到底层 run-dsh-agent.ps1 脚本，请检查插件安装路径。"
        }
        default {
            Write-Output ("[DIAG] 任务执行异常退出 (exit " + $exitCode + ")，请在看板日志中排查具体原因。")
        }
    }
}

exit $exitCode
