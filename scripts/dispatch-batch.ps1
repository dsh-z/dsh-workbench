# dispatch-batch.ps1
# 多路并发派发与写隔离预检脚本（Windows PowerShell 5.1 兼容）
#
# 职责：
#   1. 逐份调用同目录 validate-brief.ps1 校验任务书，任一失败即中止；
#   2. workspace-write 且多份任务书时，解析各自「# 允许改动文件白名单」并检测路径交集；
#   3. -DryRun 只打印各路标题、写隔离预检结果与派发命令预览，不拉起派发进程；
#   4. 实际派发时用 System.Diagnostics.Process 分批并发调用 dispatch-dsh.ps1 -SkipValidate。
#
# 用法示例：
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\dispatch-batch.ps1 `
#       -PromptFiles .\a.md, .\b.md -Mode workspace-write -DryRun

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

    [switch]$DryRun
)

$ErrorActionPreference = "Stop"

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
        [int]$TimeoutSeconds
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

    return $dispatchArgs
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

# ---------------------------------------------------------------- 3. DryRun 预览

if ($DryRun) {
    Write-Output "[DRYRUN] 批量派发预检完成，未拉起 dispatch-dsh.ps1 或 run-dsh-watch.ps1。"
    Write-Output ("  任务书数量: " + $fileCount + "；Mode=" + $Mode + "；MaxParallel=" + $MaxParallel)
    Write-Output "  各路标题:"

    for ($i = 0; $i -lt $fileCount; $i++) {
        $title = [System.IO.Path]::GetFileNameWithoutExtension($resolvedFiles[$i])
        Write-Output ("    [" + ($i + 1) + "] " + $title)
        Write-Output ("        PromptFile: " + $resolvedFiles[$i])
    }

    Write-Output ("[DRYRUN] 写隔离预检: " + $isolationLabel)
    Write-Output ""
    Write-Output "完整派发命令预览（按 MaxParallel 分批并发）:"

    for ($i = 0; $i -lt $fileCount; $i++) {
        $title = [System.IO.Path]::GetFileNameWithoutExtension($resolvedFiles[$i])
        $dispatchArgs = Get-DispatchArgumentList `
            -DispatchScript (Join-Path $PSScriptRoot "dispatch-dsh.ps1") `
            -PromptPath $resolvedFiles[$i] `
            -Title $title `
            -WorkingDir $workPath `
            -RunMode $Mode `
            -ProjectName $Project `
            -ProviderName $Provider `
            -ModelName $Model `
            -Effort $ReasoningEffort `
            -TimeoutSeconds $TimeoutSec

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

$results = New-Object 'System.Collections.Generic.List[object]'
$batchSize = $MaxParallel

for ($offset = 0; $offset -lt $fileCount; $offset = $offset + $batchSize) {
    $batchEnd = $offset + $batchSize - 1
    if ($batchEnd -ge $fileCount) {
        $batchEnd = $fileCount - 1
    }

    $running = New-Object 'System.Collections.Generic.List[object]'

    # 先启动本批全部进程，再统一等待，确保真正并发。
    for ($i = $offset; $i -le $batchEnd; $i++) {
        $currentFile = $resolvedFiles[$i]
        $title = [System.IO.Path]::GetFileNameWithoutExtension($currentFile)

        $dispatchArgs = Get-DispatchArgumentList `
            -DispatchScript $dispatchPath `
            -PromptPath $currentFile `
            -Title $title `
            -WorkingDir $workPath `
            -RunMode $Mode `
            -ProjectName $Project `
            -ProviderName $Provider `
            -ModelName $Model `
            -Effort $ReasoningEffort `
            -TimeoutSeconds $TimeoutSec

        $argumentString = ($dispatchArgs | ForEach-Object { Format-ProcessArg -Value ([string]$_) }) -join " "

        $startInfo = New-Object System.Diagnostics.ProcessStartInfo
        $startInfo.FileName = "powershell.exe"
        $startInfo.Arguments = $argumentString
        $startInfo.UseShellExecute = $false
        $startInfo.RedirectStandardOutput = $true
        $startInfo.RedirectStandardError = $true
        $startInfo.CreateNoWindow = $true
        $startInfo.StandardOutputEncoding = [System.Text.Encoding]::Default
        $startInfo.StandardErrorEncoding = [System.Text.Encoding]::Default

        if ([System.IO.Directory]::Exists($workPath)) {
            $startInfo.WorkingDirectory = $workPath
        }

        $process = New-Object System.Diagnostics.Process
        $process.StartInfo = $startInfo

        try {
            [void]$process.Start()
            $running.Add([pscustomobject]@{
                Index      = $i
                PromptFile = $currentFile
                Title      = $title
                Process    = $process
            })
        } catch {
            $process.Dispose()
            $results.Add([pscustomobject]@{
                Index      = $i
                PromptFile = $currentFile
                Title      = $title
                ExitCode   = -1
                Output     = ""
                Error      = ("进程启动失败: " + $_.Exception.Message)
            })
        }
    }

    foreach ($entry in $running) {
        $stdoutTask = $entry.Process.StandardOutput.ReadToEndAsync()
        $stderrTask = $entry.Process.StandardError.ReadToEndAsync()

        $entry.Process.WaitForExit()

        $stdout = ""
        $stderr = ""
        try {
            $stdout = $stdoutTask.Result
        } catch {
            $stdout = ""
        }
        try {
            $stderr = $stderrTask.Result
        } catch {
            $stderr = ""
        }

        $results.Add([pscustomobject]@{
            Index      = $entry.Index
            PromptFile = $entry.PromptFile
            Title      = $entry.Title
            ExitCode   = $entry.Process.ExitCode
            Output     = $stdout
            Error      = $stderr
        })

        $entry.Process.Dispose()
    }
}

$orderedResults = @($results | Sort-Object Index)

foreach ($result in $orderedResults) {
    Write-Output ("[INFO] 第 " + ($result.Index + 1) + " 路完成: " + $result.Title + "（exit " + $result.ExitCode + "）")

    if (-not [string]::IsNullOrWhiteSpace($result.Output)) {
        foreach ($line in @($result.Output -split '\r\n|\n|\r')) {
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
    Write-Output ("[SUMMARY] 批量派发完成: " + $fileCount + "/" + $fileCount + " 路退出码均为 0")
    exit 0
}

Write-Output ("[SUMMARY] 批量派发完成: " + ($fileCount - $failedResults.Count) + "/" + $fileCount + " 路成功，" + $failedResults.Count + " 路失败")
foreach ($failed in $failedResults) {
    Write-Output ("  [FAIL] 第 " + ($failed.Index + 1) + " 路 " + $failed.Title + "（exit " + $failed.ExitCode + "）")
}

exit 1
