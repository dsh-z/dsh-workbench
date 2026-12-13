# dispatch-batch.ps1
# 多路并发派发与写隔离预检脚本（Windows PowerShell 5.1 兼容）
#
# 职责：
#   1. 逐份调用同目录 validate-brief.ps1 校验任务书，任一失败即中止；
#   2. workspace-write 且多份任务书时，解析各自「# 允许改动文件白名单」并检测路径交集；
#   3. -DryRun 只打印各路标题、写隔离预检结果与派发命令预览，不拉起派发进程；
#   4. 实际派发时用动态滑动窗口槽位池并发调用 dispatch-dsh.ps1 -SkipValidate：
#      任一路退出立刻回收槽位并补位启动下一路，不再整批空等；
#   5. 可选 -UseWorktree：为每路任务分配独立临时 Git Worktree 做物理隔离，
#      有改动导出补丁并保留 worktree，无改动且成功则自动清理。
#
# 用法示例：
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\dispatch-batch.ps1 `
#       -PromptFiles .\a.md, .\b.md -Mode workspace-write -DryRun
#
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\dispatch-batch.ps1 `
#       -PromptFiles .\a.md, .\b.md -Mode workspace-write -MaxParallel 4 `
#       -UseWorktree -WorktreeRoot .\output\worktrees -KeepWorktree

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string[]]$PromptFiles,

    [ValidateSet("read-only", "workspace-write")]
    [string]$Mode = "read-only",

    [string]$WorkDir = (Get-Location).Path,

    [string]$Project = "",

    [string]$Provider = "magpie",

    [string]$Model = "workbuddy/deepseek-v4.1-flash",

    [ValidateSet("off", "minimal", "low", "medium", "high", "xhigh", "max")]
    [string]$ReasoningEffort = "off",

    [int]$TimeoutSec = 300,

    [ValidateRange(1, 8)]
    [int]$MaxParallel = 4,

    [switch]$DryRun,

    # 透传给 dispatch-dsh.ps1：恢复全量透传调试行为（终端不截断）。
    [switch]$RawStream,

    # 透传给 dispatch-dsh.ps1：原始日志归档根目录。
    [string]$OutputRoot = "",

    # 可选：为每路任务分配独立临时 Git Worktree 做物理隔离（仅 Mode=workspace-write 生效）。
    [switch]$UseWorktree,

    # Worktree 根目录；为空时使用 <WorkDir>\output\worktrees。
    [string]$WorktreeRoot = "",

    # 默认保留含改动的 worktree 以便核对合入；无改动且成功者未指定本开关时自动清理。
    [switch]$KeepWorktree,

    # 透传给 dispatch-dsh.ps1：任务熔断键；留空则由 dispatch-dsh.ps1 按任务书名推导。
    # 批量多路时每路自动追加 -idxN 后缀，避免多份任务书共用同一熔断计数。
    [string]$TaskKey = "",

    # 透传给 dispatch-dsh.ps1：连续失败多少次触发熔断。
    [ValidateRange(1, 10)]
    [int]$MaxConsecutiveFailures = 2,

    # 透传给 dispatch-dsh.ps1：派发前重置该任务键的熔断计数。
    [switch]$ResetCircuit,

    # 透传给 dispatch-dsh.ps1：跳过熔断门禁（排障用）。
    [switch]$DisableCircuitBreaker
)

$ErrorActionPreference = "Stop"

# 子进程输出统一按「原始字节 → 解码」处理，编码对象只建一次。
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Resolve-FullPath {
    param([string]$Path)

    if ([System.IO.Path]::IsPathRooted($Path)) {
        return [System.IO.Path]::GetFullPath($Path)
    }

    return [System.IO.Path]::GetFullPath((Join-Path (Get-Location).Path $Path))
}

# 命令预览用：仅在含空白或引号时加引号。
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

# 每路耗时统一显示为一位小数（不受区域小数分隔符影响）。
function Format-SecondsText {
    param([double]$Seconds)

    return $Seconds.ToString('0.0', [System.Globalization.CultureInfo]::InvariantCulture)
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

# 解码子进程原始字节：优先严格 UTF-8，失败则按系统 ANSI 代码页（兼容 5.1 中文输出）。
function ConvertFrom-OutputBytes {
    param([byte[]]$Bytes)

    if (($null -eq $Bytes) -or ($Bytes.Length -eq 0)) {
        return ''
    }

    $offset = 0
    if (($Bytes.Length -ge 3) -and ($Bytes[0] -eq 0xEF) -and ($Bytes[1] -eq 0xBB) -and ($Bytes[2] -eq 0xBF)) {
        $offset = 3
    }
    $count = $Bytes.Length - $offset

    $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
    try {
        return $strictUtf8.GetString($Bytes, $offset, $count)
    } catch {
        $ansiEncoding = $null
        try {
            $ansiEncoding = [System.Text.Encoding]::GetEncoding([System.Globalization.CultureInfo]::CurrentCulture.TextInfo.ANSICodePage)
        } catch {
            $ansiEncoding = $null
        }
        if ($null -ne $ansiEncoding) {
            return $ansiEncoding.GetString($Bytes, $offset, $count)
        }
        return (New-Object System.Text.UTF8Encoding($false)).GetString($Bytes, $offset, $count)
    }
}

# 解析任务书「# 允许改动文件白名单」章节中的列表项，返回规范化绝对路径。
# 支持：`- ` / `* ` 列表项、反引号路径、无引号路径字段、行内 HTML/# 注释。
function Get-BriefWhitelistPaths {
    param(
        [string]$Path,
        [string]$WorkRoot
    )

    $paths = New-Object 'System.Collections.Generic.List[string]'

    if (-not [System.IO.File]::Exists($Path)) {
        return $paths
    }

    try {
        $content = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    } catch {
        return $paths
    }

    $content = $content.TrimStart([char]0xFEFF)
    $lines = @($content -split '\r\n|\n|\r')

    $headingPattern = '^#\s+允许改动文件白名单\s*$'
    $headingIndex = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match $headingPattern) {
            $headingIndex = $i
            break
        }
    }

    if ($headingIndex -lt 0) {
        return $paths
    }

    $endIndex = $lines.Count - 1
    for ($j = $headingIndex + 1; $j -lt $lines.Count; $j++) {
        if ($lines[$j] -match '^#\s+') {
            $endIndex = $j - 1
            break
        }
    }

    $listItemPattern = '^\s*[-*]\s+(.+)$'

    for ($i = $headingIndex + 1; $i -le $endIndex; $i++) {
        $line = $lines[$i]
        if ([string]::IsNullOrWhiteSpace($line)) {
            continue
        }
        if ($line -notmatch $listItemPattern) {
            continue
        }

        $item = $Matches[1]

        # 去掉 HTML 注释与行内 # 注释，仅保留路径字段。
        $item = [regex]::Replace($item, '<!--.*?-->', ' ')
        $commentIndex = $item.IndexOf('#')
        if ($commentIndex -ge 0) {
            $item = $item.Substring(0, $commentIndex)
        }

        $token = ''
        $tickMatch = [regex]::Match($item, '`([^`]+)`')
        if ($tickMatch.Success) {
            $token = $tickMatch.Groups[1].Value
        } else {
            $trimmedItem = $item.Trim()
            if ($trimmedItem.Length -eq 0) {
                continue
            }
            $token = ($trimmedItem -split '\s+')[0]
        }

        $token = $token.Trim()
        $token = $token.Trim([char[]]@('"', "'"))
        $token = $token.TrimEnd([char[]]@('。', '，', '；', '：', '、', '）', '】', '.', ',', ';', ':', '(', ')', '[', ']'))

        if ([string]::IsNullOrWhiteSpace($token)) {
            continue
        }
        if ($token -match '^(?i)(无|无改动|不适用|n/?a|none|—)$') {
            continue
        }
        # 非路径字段（不含目录分隔符且无扩展名）不参与写隔离比较。
        if (($token -notmatch '[\\/]') -and ($token -notmatch '\.[A-Za-z0-9]')) {
            continue
        }

        $candidate = $token.Replace('/', '\')
        try {
            if ([System.IO.Path]::IsPathRooted($candidate)) {
                $fullPath = [System.IO.Path]::GetFullPath($candidate)
            } else {
                $fullPath = [System.IO.Path]::GetFullPath((Join-Path $WorkRoot $candidate))
            }
        } catch {
            continue
        }

        if ($fullPath.Length -gt 3) {
            $fullPath = $fullPath.TrimEnd([char[]]@('\', '/'))
        }

        $paths.Add($fullPath)
    }

    return $paths
}

function Get-DispatchArgumentList {
    param(
        [string]$DispatchScript,
        [string]$PromptPath,
        [string]$Title,
        [string]$WorkingDir,
        [string]$RunMode,
        [string]$ProjectName,
        [string]$ProviderName,
        [string]$ModelName,
        [string]$Effort,
        [int]$TimeoutSeconds,
        [switch]$RawStream,
        [string]$OutputRoot,
        [string]$TaskKey = "",
        [int]$MaxConsecutiveFailures = 0,
        [switch]$ResetCircuit,
        [switch]$DisableCircuitBreaker
    )

    $dispatchArgs = @(
        "-NoProfile",
        "-ExecutionPolicy", "Bypass",
        "-File", $DispatchScript,
        "-PromptFile", $PromptPath,
        "-Title", $Title,
        "-WorkDir", $WorkingDir,
        "-Mode", $RunMode,
        "-Provider", $ProviderName,
        "-Model", $ModelName,
        "-ReasoningEffort", $Effort,
        "-TimeoutSec", [string]$TimeoutSeconds,
        "-SkipValidate"
    )

    if (-not [string]::IsNullOrWhiteSpace($ProjectName)) {
        $dispatchArgs = $dispatchArgs + @("-Project", $ProjectName)
    }

    if ($RawStream) {
        $dispatchArgs = $dispatchArgs + @("-RawStream")
    }

    if (-not [string]::IsNullOrWhiteSpace($OutputRoot)) {
        $dispatchArgs = $dispatchArgs + @("-OutputRoot", $OutputRoot)
    }

    if (-not [string]::IsNullOrWhiteSpace($TaskKey)) {
        $dispatchArgs = $dispatchArgs + @("-TaskKey", $TaskKey)
    }

    # 0 表示未显式指定，交由 dispatch-dsh.ps1 使用自身默认值。
    if ($MaxConsecutiveFailures -gt 0) {
        $dispatchArgs = $dispatchArgs + @("-MaxConsecutiveFailures", [string]$MaxConsecutiveFailures)
    }

    if ($ResetCircuit) {
        $dispatchArgs = $dispatchArgs + @("-ResetCircuit")
    }

    if ($DisableCircuitBreaker) {
        $dispatchArgs = $dispatchArgs + @("-DisableCircuitBreaker")
    }

    return $dispatchArgs
}

# 每路熔断键：批量多路时在基键后追加 -idxN，保证各任务独立计数。
function Get-RouteTaskKey {
    param(
        [string]$BaseTaskKey,
        [int]$RouteIndex,
        [int]$RouteCount
    )

    if ([string]::IsNullOrWhiteSpace($BaseTaskKey)) {
        return ''
    }

    $trimmedKey = $BaseTaskKey.Trim()
    if ($RouteCount -le 1) {
        return $trimmedKey
    }

    return ($trimmedKey + '-idx' + ($RouteIndex + 1))
}

# 批次时间戳：worktree 目录与补丁文件命名共用，避免同秒重名冲突。
function Get-BatchStamp {
    return (Get-Date).ToString('yyyyMMdd-HHmmss', [System.Globalization.CultureInfo]::InvariantCulture)
}

# 归档根目录解析：空值取 <WorkDir>\output\runs，与 dispatch-dsh.ps1 保持一致。
function Resolve-ArchiveBase {
    param(
        [string]$OutputRoot,
        [string]$WorkingDir
    )

    if ([string]::IsNullOrWhiteSpace($OutputRoot)) {
        return [System.IO.Path]::GetFullPath((Join-Path $WorkingDir 'output\runs'))
    }
    if ([System.IO.Path]::IsPathRooted($OutputRoot)) {
        return [System.IO.Path]::GetFullPath($OutputRoot)
    }
    return [System.IO.Path]::GetFullPath((Join-Path (Get-Location).Path $OutputRoot))
}

# 调用 git 并同步收集退出码与 stdout/stderr；避免原生命令 stderr 在 EAP=Stop 下抛错。
function Invoke-GitCommand {
    param(
        [string]$WorkingPath,
        [string[]]$GitArguments
    )

    $argList = @()
    if (-not [string]::IsNullOrWhiteSpace($WorkingPath)) {
        $argList = $argList + @("-C", $WorkingPath)
    }
    $argList = $argList + @($GitArguments)

    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = "git"
    $startInfo.Arguments = (($argList | ForEach-Object { Format-ProcessArg -Value ([string]$_) }) -join " ")
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.CreateNoWindow = $true
    $startInfo.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $startInfo.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    if ([System.IO.Directory]::Exists($WorkingPath)) {
        $startInfo.WorkingDirectory = $WorkingPath
    }

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $startInfo

    try {
        [void]$process.Start()
        $stdout = $process.StandardOutput.ReadToEnd()
        $stderr = $process.StandardError.ReadToEnd()
        [void]$process.WaitForExit()
        $exitCode = $process.ExitCode
    } catch {
        $process.Dispose()
        return [pscustomobject]@{
            ExitCode = -1
            StdOut   = ""
            StdErr   = $_.Exception.Message
        }
    }

    $process.Dispose()

    return [pscustomobject]@{
        ExitCode = $exitCode
        StdOut   = $stdout
        StdErr   = $stderr
    }
}

# ---------------------------------------------------------------- 参数解析

$fileList = @($PromptFiles)

# powershell.exe -File 传入数组参数时只能用逗号拼接单个 token；
# 为兼容该调用方式，把“整段路径不存在但含逗号”的条目拆成多份任务书。
$expandedFiles = New-Object 'System.Collections.Generic.List[string]'
foreach ($entry in $fileList) {
    if ([string]::IsNullOrWhiteSpace($entry)) {
        continue
    }

    if (($entry.IndexOf(',') -ge 0) -and (-not [System.IO.File]::Exists($entry))) {
        foreach ($piece in ($entry -split ',')) {
            $trimmedPiece = $piece.Trim()
            if ($trimmedPiece.Length -gt 0) {
                $expandedFiles.Add($trimmedPiece)
            }
        }
    } else {
        $expandedFiles.Add($entry)
    }
}

$fileList = @($expandedFiles)
$fileCount = $fileList.Count

if ($fileCount -eq 0) {
    Write-Output "[FAIL] 未提供任何任务书（PromptFiles 为空）。"
    exit 1
}

try {
    $workPath = Resolve-FullPath -Path $WorkDir
} catch {
    Write-Output "[FAIL] WorkDir 路径解析失败，已中止。"
    Write-Output ("  [FAIL] " + $_.Exception.Message)
    exit 2
}

$resolvedFiles = New-Object 'System.Collections.Generic.List[string]'
foreach ($item in $fileList) {
    if ([string]::IsNullOrWhiteSpace($item)) {
        Write-Output "[FAIL] PromptFiles 中存在空路径，已中止。"
        exit 1
    }

    try {
        $resolvedFiles.Add((Resolve-FullPath -Path $item))
    } catch {
        Write-Output ("[FAIL] 任务书路径解析失败: " + $item)
        Write-Output ("  [FAIL] " + $_.Exception.Message)
        exit 2
    }
}

# ---------------------------------------------------------------- 1. 逐份校验

$validatorPath = Join-Path $PSScriptRoot "validate-brief.ps1"
if (-not [System.IO.File]::Exists($validatorPath)) {
    Write-Output ("[FAIL] 未找到同目录校验脚本: " + $validatorPath)
    exit 2
}

for ($i = 0; $i -lt $fileCount; $i++) {
    $currentFile = $resolvedFiles[$i]
    Write-Output ("[INFO] 校验任务书 (" + ($i + 1) + "/" + $fileCount + "): " + $currentFile)

    $validatorArgs = @(
        "-NoProfile",
        "-ExecutionPolicy", "Bypass",
        "-File", $validatorPath,
        "-PromptFile", $currentFile,
        "-Mode", $Mode
    )

    & powershell.exe @validatorArgs
    $validatorExit = $LASTEXITCODE
    if ($null -eq $validatorExit) {
        $validatorExit = 0
    }

    if ($validatorExit -ne 0) {
        Write-Output ("[FAIL] 任务书校验未通过（exit " + $validatorExit + "）: " + $currentFile)
        Write-Output "[FAIL] 批量派发已中止。"
        exit 1
    }
}

Write-Output ("[PASS] 全部任务书校验通过（" + $fileCount + " 份，Mode=" + $Mode + "）。")

# ---------------------------------------------------------------- 2. 写隔离预检

$isolationLabel = "已跳过（仅 1 份任务书，无需隔离）"
if ($Mode -eq "read-only") {
    $isolationLabel = "已跳过（Mode=read-only，不涉及写隔离）"
} elseif ($fileCount -gt 1) {
    $seenPaths = New-Object 'System.Collections.Generic.Dictionary[string,object]'
    $conflictPath = ""
    $conflictFirst = ""
    $conflictSecond = ""

    for ($i = 0; $i -lt $fileCount; $i++) {
        if ($conflictPath.Length -gt 0) {
            break
        }

        $currentFile = $resolvedFiles[$i]
        $whitelistPaths = @(Get-BriefWhitelistPaths -Path $currentFile -WorkRoot $workPath)

        foreach ($itemPath in $whitelistPaths) {
            $key = $itemPath.ToLowerInvariant()

            if ($seenPaths.ContainsKey($key)) {
                $previous = $seenPaths[$key]
                if ($previous.Index -ne $i) {
                    $conflictPath = $itemPath
                    $conflictFirst = $previous.File
                    $conflictSecond = $currentFile
                    break
                }
            } else {
                $seenPaths.Add($key, [pscustomobject]@{
                    Index = $i
                    File  = $currentFile
                })
            }
        }
    }

    if ($conflictPath.Length -gt 0) {
        Write-Output ("[FAIL] 写隔离冲突: " + $conflictPath + " 同时出现在 " + $conflictFirst + " 与 " + $conflictSecond)
        Write-Output "[FAIL] 批量派发已中止。"
        exit 1
    }

    $isolationLabel = "通过（" + $fileCount + " 份任务书白名单无路径交集）"
}

# ---------------------------------------------------------------- 3. Worktree 规划

# 仅在 workspace-write 下生效；其余模式即使传了 -UseWorktree 也保持既有行为。
$useWorktreeActive = $false
if ($UseWorktree) {
    if ($Mode -eq "workspace-write") {
        $useWorktreeActive = $true
    } else {
        Write-Output "[INFO] -UseWorktree 已忽略（仅 Mode=workspace-write 生效）。"
    }
}

$batchStamp = Get-BatchStamp
$worktreeRoot = ""
if ($useWorktreeActive) {
    if ([string]::IsNullOrWhiteSpace($WorktreeRoot)) {
        $worktreeRoot = [System.IO.Path]::GetFullPath((Join-Path $workPath 'output\worktrees'))
    } elseif ([System.IO.Path]::IsPathRooted($WorktreeRoot)) {
        $worktreeRoot = [System.IO.Path]::GetFullPath($WorktreeRoot)
    } else {
        $worktreeRoot = [System.IO.Path]::GetFullPath((Join-Path $workPath $WorktreeRoot))
    }
}

$archiveBase = Resolve-ArchiveBase -OutputRoot $OutputRoot -WorkingDir $workPath
$patchesRoot = Join-Path $archiveBase 'patches'

# ---------------------------------------------------------------- 4. DryRun 预览

if ($DryRun) {
    Write-Output "[DRYRUN] 批量派发预检完成，未拉起 dispatch-dsh.ps1 或 run-dsh-watch.ps1。"
    Write-Output ("  任务书数量: " + $fileCount + "；Mode=" + $Mode + "；MaxParallel=" + $MaxParallel + "；调度模式=滑动窗口")
    Write-Output "  各路标题:"

    for ($i = 0; $i -lt $fileCount; $i++) {
        $title = [System.IO.Path]::GetFileNameWithoutExtension($resolvedFiles[$i])
        Write-Output ("    [" + ($i + 1) + "] " + $title)
        Write-Output ("        PromptFile: " + $resolvedFiles[$i])
    }

    if ($useWorktreeActive) {
        Write-Output ("[DRYRUN] Worktree 隔离: 已启用（根目录 " + $worktreeRoot + "，批次 " + $batchStamp + "）")
        for ($i = 0; $i -lt $fileCount; $i++) {
            $plannedWorktree = Join-Path $worktreeRoot ($batchStamp + "-idx" + ($i + 1))
            Write-Output ("    [" + ($i + 1) + "] Worktree: " + $plannedWorktree + "（规划，未实际执行 git worktree add）")
        }
    }

    Write-Output ("[DRYRUN] 写隔离预检: " + $isolationLabel)
    Write-Output ""
    Write-Output ("完整派发命令预览（滑动窗口补位，MaxParallel=" + $MaxParallel + "）:")

    for ($i = 0; $i -lt $fileCount; $i++) {
        $title = [System.IO.Path]::GetFileNameWithoutExtension($resolvedFiles[$i])
        $previewWorkDir = $workPath
        if ($useWorktreeActive) {
            $previewWorkDir = Join-Path $worktreeRoot ($batchStamp + "-idx" + ($i + 1))
        }

        $routeTaskKey = Get-RouteTaskKey -BaseTaskKey $TaskKey -RouteIndex $i -RouteCount $fileCount

        $dispatchArgs = Get-DispatchArgumentList `
            -DispatchScript (Join-Path $PSScriptRoot "dispatch-dsh.ps1") `
            -PromptPath $resolvedFiles[$i] `
            -Title $title `
            -WorkingDir $previewWorkDir `
            -RunMode $Mode `
            -ProjectName $Project `
            -ProviderName $Provider `
            -ModelName $Model `
            -Effort $ReasoningEffort `
            -TimeoutSeconds $TimeoutSec `
            -RawStream $RawStream `
            -OutputRoot $OutputRoot `
            -TaskKey $routeTaskKey `
            -MaxConsecutiveFailures $MaxConsecutiveFailures `
            -ResetCircuit $ResetCircuit `
            -DisableCircuitBreaker $DisableCircuitBreaker

        $previewArgs = @("powershell.exe") + $dispatchArgs
        $previewText = ($previewArgs | ForEach-Object { Format-CommandArg -Value ([string]$_) }) -join " "
        Write-Output ("  [" + ($i + 1) + "] " + $previewText)
    }

    Write-Output ""
    Write-Output "[DRYRUN] exit 0"
    exit 0
}

# ---------------------------------------------------------------- 4. 实际派发

$dispatchPath = Join-Path $PSScriptRoot "dispatch-dsh.ps1"
if (-not [System.IO.File]::Exists($dispatchPath)) {
    Write-Output ("[FAIL] 派发脚本不存在: " + $dispatchPath)
    exit 2
}

Write-Output ("[INFO] 写隔离预检: " + $isolationLabel)

# Worktree 隔离前置：真实执行前必须确认 WorkDir 是有效 Git 工作树。
if ($useWorktreeActive) {
    $repoCheck = Invoke-GitCommand -WorkingPath $workPath -GitArguments @("rev-parse", "--is-inside-work-tree")
    $repoFlag = ""
    if ($repoCheck.ExitCode -eq 0) {
        $repoFlag = $repoCheck.StdOut.Trim()
    }
    if ($repoFlag -ne "true") {
        Write-Output ("[FAIL] -UseWorktree 需要有效 Git 仓库，当前 WorkDir 不是工作树: " + $workPath)
        if ($repoCheck.StdErr.Trim().Length -gt 0) {
            Write-Output ("  [FAIL] " + $repoCheck.StdErr.Trim())
        }
        Write-Output "[FAIL] 批量派发已中止。"
        exit 1
    }

    if (-not [System.IO.Directory]::Exists($worktreeRoot)) {
        try {
            [void][System.IO.Directory]::CreateDirectory($worktreeRoot)
        } catch {
            Write-Output ("[FAIL] Worktree 根目录创建失败: " + $worktreeRoot)
            Write-Output ("  [FAIL] " + $_.Exception.Message)
            exit 1
        }
    }

    Write-Output ("[INFO] Worktree 隔离: 已启用（根目录 " + $worktreeRoot + "，批次 " + $batchStamp + "，KeepWorktree=" + [bool]$KeepWorktree + "）")
}

$results = New-Object 'System.Collections.Generic.List[object]'

# 动态滑动窗口槽位池：$nextIndex 为下一个待启动下标，$running 为活跃槽位。
$running = New-Object 'System.Collections.Generic.List[object]'
$nextIndex = 0

while (($nextIndex -lt $fileCount) -or ($running.Count -gt 0)) {
    # 有空槽位就立刻补位启动，不等整批结束。
    while (($running.Count -lt $MaxParallel) -and ($nextIndex -lt $fileCount)) {
        $i = $nextIndex
        $nextIndex = $nextIndex + 1

        $currentFile = $resolvedFiles[$i]
        $title = [System.IO.Path]::GetFileNameWithoutExtension($currentFile)
        $slotWorkDir = $workPath
        $slotWorktree = ""

        if ($useWorktreeActive) {
            $slotWorktree = Join-Path $worktreeRoot ($batchStamp + "-idx" + ($i + 1))

            if ([System.IO.Directory]::Exists($slotWorktree)) {
                [void](Invoke-GitCommand -WorkingPath $workPath -GitArguments @("worktree", "remove", "--force", $slotWorktree))
                if ([System.IO.Directory]::Exists($slotWorktree)) {
                    try {
                        [System.IO.Directory]::Delete($slotWorktree, $true)
                    } catch {
                    }
                }
            }

            $addResult = Invoke-GitCommand -WorkingPath $workPath -GitArguments @("worktree", "add", "--detach", $slotWorktree, "HEAD")
            if ($addResult.ExitCode -ne 0) {
                $addError = $addResult.StdErr.Trim()
                if ($addError.Length -eq 0) {
                    $addError = $addResult.StdOut.Trim()
                }
                $results.Add([pscustomobject]@{
                    Index        = $i
                    PromptFile   = $currentFile
                    Title        = $title
                    ExitCode     = -1
                    Output       = ""
                    Error        = ("worktree add 失败: " + $addError)
                    DurationSec  = 0.0
                    Worktree     = $slotWorktree
                    PatchPath    = ""
                    WorktreeNote = "worktree 创建失败，本路未执行"
                })
                continue
            }

            $slotWorkDir = $slotWorktree
        }

        $routeTaskKey = Get-RouteTaskKey -BaseTaskKey $TaskKey -RouteIndex $i -RouteCount $fileCount

        $dispatchArgs = Get-DispatchArgumentList `
            -DispatchScript $dispatchPath `
            -PromptPath $currentFile `
            -Title $title `
            -WorkingDir $slotWorkDir `
            -RunMode $Mode `
            -ProjectName $Project `
            -ProviderName $Provider `
            -ModelName $Model `
            -Effort $ReasoningEffort `
            -TimeoutSeconds $TimeoutSec `
            -RawStream $RawStream `
            -OutputRoot $OutputRoot `
            -TaskKey $routeTaskKey `
            -MaxConsecutiveFailures $MaxConsecutiveFailures `
            -ResetCircuit $ResetCircuit `
            -DisableCircuitBreaker $DisableCircuitBreaker

        $argumentString = ($dispatchArgs | ForEach-Object { Format-ProcessArg -Value ([string]$_) }) -join " "

        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = "powershell.exe"
        $startInfo.Arguments = $argumentString
        $startInfo.UseShellExecute = $false
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $startInfo.CreateNoWindow = $true
        $startInfo.StandardOutputEncoding = $utf8NoBom
        $startInfo.StandardErrorEncoding = $utf8NoBom

        if ([System.IO.Directory]::Exists($slotWorkDir)) {
            $startInfo.WorkingDirectory = $slotWorkDir
        }

        $process = New-Object System.Diagnostics.Process
        $process.StartInfo = $startInfo
        $routeTimer = [System.Diagnostics.Stopwatch]::StartNew()

        $stdoutBuffer = New-Object System.IO.MemoryStream
        $stderrBuffer = New-Object System.IO.MemoryStream

        try {
            [void]$process.Start()
            # 启动即挂异步原始字节读取，避免管道缓冲区写满造成子进程阻塞；
            # 读原始字节再统一解码，避免按系统默认代码页（GB2312）解码 UTF-8 输出导致中文乱码。
            $stdoutTask = $process.StandardOutput.BaseStream.CopyToAsync($stdoutBuffer)
            $stderrTask = $process.StandardError.BaseStream.CopyToAsync($stderrBuffer)
            $running.Add([pscustomobject]@{
                Index        = $i
                PromptFile   = $currentFile
                Title        = $title
                Process      = $process
                Timer        = $routeTimer
                StdoutTask   = $stdoutTask
                StderrTask   = $stderrTask
                StdoutBuffer = $stdoutBuffer
                StderrBuffer = $stderrBuffer
                Worktree     = $slotWorktree
            })
        } catch {
            $routeTimer.Stop()
            $stdoutBuffer.Dispose()
            $stderrBuffer.Dispose()
            $process.Dispose()
            $results.Add([pscustomobject]@{
                Index        = $i
                PromptFile   = $currentFile
                Title        = $title
                ExitCode     = -1
                Output       = ""
                Error        = ("进程启动失败: " + $_.Exception.Message)
                DurationSec  = 0.0
                Worktree     = $slotWorktree
                PatchPath    = ""
                WorktreeNote = "进程启动失败"
            })
        }
    }

    # 回收已结束的槽位，立刻腾出并发名额给下一路。
    $reclaimed = 0
    for ($p = $running.Count - 1; $p -ge 0; $p--) {
        $slot = $running[$p]

        $hasExited = $false
        try {
            $hasExited = $slot.Process.HasExited
        } catch {
            $hasExited = $true
        }
        if (-not $hasExited) {
            continue
        }

        $stdout = ""
        $stderr = ""
        # 等待字节拷贝任务收尾（进程已退出，管道 EOF 随即到达），再按 UTF-8/ANSI 解码。
        try {
            [void]$slot.StdoutTask.Wait(10000)
        } catch {
        }
        try {
            [void]$slot.StderrTask.Wait(10000)
        } catch {
        }
        try {
            $stdout = ConvertFrom-OutputBytes -Bytes $slot.StdoutBuffer.ToArray()
        } catch {
            $stdout = ""
        }
        try {
            $stderr = ConvertFrom-OutputBytes -Bytes $slot.StderrBuffer.ToArray()
        } catch {
            $stderr = ""
        }
        try {
            $slot.StdoutBuffer.Dispose()
        } catch {
        }
        try {
            $slot.StderrBuffer.Dispose()
        } catch {
        }

        $slot.Timer.Stop()
        $durationSec = $slot.Timer.Elapsed.TotalSeconds

        $exitCode = -1
        try {
            $exitCode = $slot.Process.ExitCode
        } catch {
            $exitCode = -1
        }
        try {
            $slot.Process.Dispose()
        } catch {
        }

        # 该路 worktree 收尾：有改动导出补丁并保留，无改动且成功则自动清理。
        $patchPath = ""
        $worktreeNote = ""
        if ($slot.Worktree.Length -gt 0) {
            $statusResult = Invoke-GitCommand -WorkingPath $slot.Worktree -GitArguments @("status", "--porcelain")
            $statusText = $statusResult.StdOut.Trim()

            if (($statusResult.ExitCode -eq 0) -and ($statusText.Length -gt 0)) {
                # 先暂存（含新增文件）再导出与 HEAD 的完整差异，便于后续核对合入。
                [void](Invoke-GitCommand -WorkingPath $slot.Worktree -GitArguments @("add", "-A"))
                if (-not [System.IO.Directory]::Exists($patchesRoot)) {
                    [void][System.IO.Directory]::CreateDirectory($patchesRoot)
                }

                $patchPath = Join-Path $patchesRoot ($batchStamp + "-idx" + ($slot.Index + 1) + ".patch")
                $diffResult = Invoke-GitCommand -WorkingPath $slot.Worktree -GitArguments @("diff", "--cached", "HEAD")

                try {
                    [System.IO.File]::WriteAllText($patchPath, $diffResult.StdOut, (New-Object System.Text.UTF8Encoding($false)))
                    $worktreeNote = "检测到改动，已保留 worktree 并导出补丁"
                } catch {
                    $patchPath = ""
                    $worktreeNote = ("补丁写入失败: " + $_.Exception.Message)
                }
            } elseif (($exitCode -eq 0) -and (-not $KeepWorktree)) {
                $removeResult = Invoke-GitCommand -WorkingPath $workPath -GitArguments @("worktree", "remove", "--force", $slot.Worktree)
                if ($removeResult.ExitCode -eq 0) {
                    $worktreeNote = "无改动，已自动清理 worktree"
                } else {
                    $worktreeNote = ("无改动，但自动清理失败: " + $removeResult.StdErr.Trim())
                }
            } elseif (-not $KeepWorktree) {
                $worktreeNote = "无改动但退出码非 0，已保留 worktree 便于排查"
            } else {
                $worktreeNote = "无改动，按 -KeepWorktree 保留 worktree"
            }
        }

        $results.Add([pscustomobject]@{
            Index        = $slot.Index
            PromptFile   = $slot.PromptFile
            Title        = $slot.Title
            ExitCode     = $exitCode
            Output       = $stdout
            Error        = $stderr
            DurationSec  = $durationSec
            Worktree     = $slot.Worktree
            PatchPath    = $patchPath
            WorktreeNote = $worktreeNote
        })

        $running.RemoveAt($p)
        $reclaimed = $reclaimed + 1
    }

    # 本轮一个槽位都没回收且仍有活跃进程时短暂轮询，避免空转占满 CPU。
    if (($running.Count -gt 0) -and ($reclaimed -eq 0)) {
        Start-Sleep -Milliseconds 150
    }
}

$orderedResults = @($results | Sort-Object Index)

foreach ($result in $orderedResults) {
    $durationText = Format-SecondsText -Seconds ([double]$result.DurationSec)
    Write-Output ("[INFO] 第 " + ($result.Index + 1) + " 路完成: " + $result.Title + "（exit " + $result.ExitCode + "，耗时 " + $durationText + "s）")

    $resultWorktree = [string]$result.Worktree
    if (-not [string]::IsNullOrWhiteSpace($resultWorktree)) {
        Write-Output ("    Worktree: " + $resultWorktree)
        $resultPatch = [string]$result.PatchPath
        if (-not [string]::IsNullOrWhiteSpace($resultPatch)) {
            Write-Output ("    补丁: " + $resultPatch)
        }
        $resultNote = [string]$result.WorktreeNote
        if (-not [string]::IsNullOrWhiteSpace($resultNote)) {
            Write-Output ("    Worktree 处理: " + $resultNote)
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($result.Output)) {
        $stdoutLines = @($result.Output -split '\r\n|\n|\r')
        $lineCount = $stdoutLines.Count
        while (($lineCount -gt 0) -and ($stdoutLines[$lineCount - 1].Length -eq 0)) {
            $lineCount = $lineCount - 1
        }

        if ($lineCount -gt 0) {
            $stdoutLines = @($stdoutLines[0..($lineCount - 1)])
        } else {
            $stdoutLines = @()
        }

        # 非 -RawStream 时单路回执超过 80 行做保护性截断：前 15 行 + 省略提示 + 后 40 行。
        if ((-not $RawStream) -and ($stdoutLines.Count -gt 80)) {
            $totalLines = $stdoutLines.Count
            $omittedLines = $totalLines - 55
            $headLines = @($stdoutLines[0..14])
            $tailLines = @($stdoutLines[($totalLines - 40)..($totalLines - 1)])
            $stdoutLines = @($headLines) + @("[... 已省略 " + $omittedLines + " 行 ...]") + @($tailLines)
        }

        foreach ($line in $stdoutLines) {
            if ($line.Length -gt 0) {
                Write-Output ("    " + $line.TrimEnd())
            }
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($result.Error)) {
        foreach ($line in @($result.Error -split '\r\n|\n|\r')) {
            if ($line.Length -gt 0) {
                Write-Output ("    [STDERR] " + $line.TrimEnd())
            }
        }
    }
}

$failedResults = @($orderedResults | Where-Object { $_.ExitCode -ne 0 })

if ($failedResults.Count -eq 0) {
    Write-Output ("[SUMMARY] 批量派发完成: " + $fileCount + "/" + $fileCount + " 路退出码均为 0；调度模式=滑动窗口(MaxParallel=" + $MaxParallel + ")")
    exit 0
}

Write-Output ("[SUMMARY] 批量派发完成: " + ($fileCount - $failedResults.Count) + "/" + $fileCount + " 路成功，" + $failedResults.Count + " 路失败；调度模式=滑动窗口(MaxParallel=" + $MaxParallel + ")")
foreach ($failed in $failedResults) {
    $failedDuration = Format-SecondsText -Seconds ([double]$failed.DurationSec)
    Write-Output ("  [FAIL] 第 " + ($failed.Index + 1) + " 路 " + $failed.Title + "（exit " + $failed.ExitCode + "，耗时 " + $failedDuration + "s）")
}

exit 1
