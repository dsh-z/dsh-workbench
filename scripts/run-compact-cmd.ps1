# run-compact-cmd.ps1
# 命令输出降噪封装：完整输出落盘 output/cmd-logs/，屏幕只留精简摘要与关键行。
# 兼容 Windows PowerShell 5.1（不使用 ?? / ?: / -Parallel）。
# 用法示例：
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\run-compact-cmd.ps1 `
#       -FilePath pytest -ArgumentList @('-q') -MaxPassLines 8
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\run-compact-cmd.ps1 `
#       -FilePath npm.cmd -ArgumentList @('test') -ShowFull

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$FilePath,

    [string[]]$ArgumentList = @(),

    [string]$WorkDir = (Get-Location).Path,

    # 为空时默认 Join-Path $WorkDir 'output\cmd-logs'
    [string]$LogDir = "",

    [ValidateRange(3, 500)]
    [int]$MaxPassLines = 15,

    [ValidateRange(5, 500)]
    [int]$MaxFailLines = 40,

    [switch]$ShowFull,

    # 兼容 shim：经 powershell.exe -File 调用时，内层 -File 会命中 -FilePath 前缀导致重复绑定。
    # 这里显式接收 -File 与剩余 token，再由下方“原始命令行回退”还原真实参数。
    [Parameter(DontShow = $true)]
    [string]$File = '',

    [Parameter(ValueFromRemainingArguments = $true, DontShow = $true)]
    [string[]]$RemainingArgs = @()
)

$ErrorActionPreference = 'Stop'

# 从原始命令行截取脚本路径之后的 token（仅用于修复被平铺的数组传参）。
function Get-FlattenedScriptTokens {
    param([string]$ScriptPath)

    $leaf = [System.IO.Path]::GetFileName($ScriptPath)
    if ([string]::IsNullOrEmpty($leaf)) {
        return $null
    }

    $argv = @([Environment]::GetCommandLineArgs())
    if ($argv.Count -eq 0) {
        return $null
    }

    $startIndex = -1
    for ($i = 0; $i -lt $argv.Count; $i++) {
        $candidateLeaf = [System.IO.Path]::GetFileName([string]$argv[$i])
        if (-not [string]::Equals($candidateLeaf, $leaf, [System.StringComparison]::OrdinalIgnoreCase)) {
            continue
        }
        if (($i -gt 0) -and (([string]$argv[$i - 1]) -match '^-[Ff]')) {
            $startIndex = $i
            break
        }
    }

    if ($startIndex -lt 0) {
        return $null
    }
    if ($startIndex -ge ($argv.Count - 1)) {
        return @()
    }

    return @($argv[($startIndex + 1)..($argv.Count - 1)])
}

# 解析脚本自身参数：-ArgumentList 持续收集，直到遇到本脚本的已知选项。
function ConvertFrom-FlattenedTokens {
    param([string[]]$Tokens)

    $knownOptions = @('-filepath', '-argumentlist', '-workdir', '-logdir', '-maxpasslines', '-maxfaillines', '-showfull')
    $parsed = @{
        FilePath     = $null
        ArgumentList = $null
        WorkDir      = $null
        LogDir       = $null
        MaxPassLines = $null
        MaxFailLines = $null
        ShowFull     = $false
    }

    $index = 0
    while ($index -lt $Tokens.Count) {
        $lower = ([string]$Tokens[$index]).ToLowerInvariant()

        if ($lower -eq '-showfull') {
            $parsed.ShowFull = $true
            $index = $index + 1
            continue
        }

        if ($lower -eq '-argumentlist') {
            $values = New-Object 'System.Collections.Generic.List[string]'
            $index = $index + 1
            while ($index -lt $Tokens.Count) {
                $candidate = ([string]$Tokens[$index]).ToLowerInvariant()
                if ($knownOptions -contains $candidate) {
                    break
                }
                $values.Add([string]$Tokens[$index])
                $index = $index + 1
            }
            $parsed.ArgumentList = $values.ToArray()
            continue
        }

        if (($lower -eq '-filepath') -or ($lower -eq '-workdir') -or ($lower -eq '-logdir') -or ($lower -eq '-maxpasslines') -or ($lower -eq '-maxfaillines')) {
            if (($index + 1) -lt $Tokens.Count) {
                $value = [string]$Tokens[$index + 1]
                if ($lower -eq '-filepath') {
                    $parsed.FilePath = $value
                } elseif ($lower -eq '-workdir') {
                    $parsed.WorkDir = $value
                } elseif ($lower -eq '-logdir') {
                    $parsed.LogDir = $value
                } elseif ($lower -eq '-maxpasslines') {
                    $parsed.MaxPassLines = $value
                } elseif ($lower -eq '-maxfaillines') {
                    $parsed.MaxFailLines = $value
                }
                $index = $index + 2
                continue
            }
        }

        $index = $index + 1
    }

    return $parsed
}

# 仅在兼容 shim 被触发时回退解析，正常参数绑定不受影响。
if ((-not [string]::IsNullOrEmpty($File)) -or (@($RemainingArgs).Count -gt 0)) {
    $flatTokens = Get-FlattenedScriptTokens -ScriptPath $PSCommandPath
    if ($null -eq $flatTokens) {
        Write-Output '[CMD][ERROR] 检测到 -File 参数绑定冲突，且无法从原始命令行还原参数。'
        exit 1
    }

    $flatParsed = ConvertFrom-FlattenedTokens -Tokens $flatTokens

    if (-not [string]::IsNullOrEmpty([string]$flatParsed.FilePath)) {
        $FilePath = [string]$flatParsed.FilePath
    }
    if ($null -ne $flatParsed.ArgumentList) {
        $ArgumentList = @($flatParsed.ArgumentList)
    }
    if ($null -ne $flatParsed.WorkDir) {
        $WorkDir = [string]$flatParsed.WorkDir
    }
    if ($null -ne $flatParsed.LogDir) {
        $LogDir = [string]$flatParsed.LogDir
    }
    if ($flatParsed.ShowFull) {
        $ShowFull = $true
    }

    if ($null -ne $flatParsed.MaxPassLines) {
        $passValue = 0
        if (-not [int]::TryParse([string]$flatParsed.MaxPassLines, [ref]$passValue)) {
            Write-Output ('[CMD][ERROR] MaxPassLines 不是整数: ' + $flatParsed.MaxPassLines)
            exit 1
        }
        if (($passValue -lt 3) -or ($passValue -gt 500)) {
            Write-Output ('[CMD][ERROR] MaxPassLines 超出范围 3-500: ' + $passValue)
            exit 1
        }
        $MaxPassLines = $passValue
    }

    if ($null -ne $flatParsed.MaxFailLines) {
        $failValue = 0
        if (-not [int]::TryParse([string]$flatParsed.MaxFailLines, [ref]$failValue)) {
            Write-Output ('[CMD][ERROR] MaxFailLines 不是整数: ' + $flatParsed.MaxFailLines)
            exit 1
        }
        if (($failValue -lt 5) -or ($failValue -gt 500)) {
            Write-Output ('[CMD][ERROR] MaxFailLines 超出范围 5-500: ' + $failValue)
            exit 1
        }
        $MaxFailLines = $failValue
    }
}

# 按 Windows 命令行（CommandLineToArgvW）规则转义单个参数。
# 仅在参数为空或含空白/引号时加引号，反斜杠只在引号前加倍。
function ConvertTo-ArgumentString {
    param([string[]]$Items)

    $parts = New-Object 'System.Collections.Generic.List[string]'

    foreach ($item in $Items) {
        $value = ''
        if ($null -ne $item) {
            $value = [string]$item
        }

        if ($value.Length -eq 0) {
            $parts.Add('""')
            continue
        }

        if ($value -notmatch '[\s"]') {
            $parts.Add($value)
            continue
        }

        $builder = New-Object System.Text.StringBuilder
        [void]$builder.Append('"')
        $backslashes = 0

        foreach ($ch in $value.ToCharArray()) {
            if ($ch -eq '\') {
                $backslashes = $backslashes + 1
                continue
            }

            if ($ch -eq '"') {
                if ($backslashes -gt 0) {
                    [void]$builder.Append(('\' * (($backslashes * 2) + 1)))
                } else {
                    [void]$builder.Append('\')
                }
                [void]$builder.Append('"')
                $backslashes = 0
                continue
            }

            if ($backslashes -gt 0) {
                [void]$builder.Append('\' * $backslashes)
                $backslashes = 0
            }
            [void]$builder.Append($ch)
        }

        if ($backslashes -gt 0) {
            [void]$builder.Append('\' * ($backslashes * 2))
        }

        [void]$builder.Append('"')
        $parts.Add($builder.ToString())
    }

    return ($parts -join ' ')
}

# 解析工作目录：相对路径基于调用方当前位置，必须真实存在。
$resolvedWorkDir = $WorkDir
if ([string]::IsNullOrWhiteSpace($resolvedWorkDir)) {
    $resolvedWorkDir = (Get-Location).Path
} elseif (-not [System.IO.Path]::IsPathRooted($resolvedWorkDir)) {
    $resolvedWorkDir = Join-Path (Get-Location).Path $resolvedWorkDir
}

if (-not (Test-Path -LiteralPath $resolvedWorkDir -PathType Container)) {
    Write-Output ('[CMD][ERROR] WorkDir 不存在: ' + $resolvedWorkDir)
    exit 1
}
$resolvedWorkDir = (Resolve-Path -LiteralPath $resolvedWorkDir).ProviderPath

# 解析日志目录：相对路径基于 WorkDir。
if ([string]::IsNullOrWhiteSpace($LogDir)) {
    $resolvedLogDir = Join-Path (Join-Path $resolvedWorkDir 'output') 'cmd-logs'
} elseif ([System.IO.Path]::IsPathRooted($LogDir)) {
    $resolvedLogDir = $LogDir
} else {
    $resolvedLogDir = Join-Path $resolvedWorkDir $LogDir
}

try {
    [void][System.IO.Directory]::CreateDirectory($resolvedLogDir)
} catch {
    Write-Output ('[CMD][ERROR] 无法创建日志目录: ' + $resolvedLogDir + ' | ' + $_.Exception.Message)
    exit 1
}

# 生成安全命令名（防止路径分隔符/非法字符进入文件名）。
$safeCmdName = [System.IO.Path]::GetFileNameWithoutExtension($FilePath)
if ([string]::IsNullOrWhiteSpace($safeCmdName)) {
    $safeCmdName = 'cmd'
}
$safeCmdName = ($safeCmdName -replace '[^\w\.-]', '_')
if ($safeCmdName.Length -gt 40) {
    $safeCmdName = $safeCmdName.Substring(0, 40)
}

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$logBase = Join-Path $resolvedLogDir ($stamp + '-' + $safeCmdName)
$logPath = $logBase + '.log'
$suffix = 1
while (Test-Path -LiteralPath $logPath) {
    $logPath = $logBase + '-' + $suffix + '.log'
    $suffix = $suffix + 1
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

$process = New-Object System.Diagnostics.Process
$startInfo = New-Object System.Diagnostics.ProcessStartInfo
$startInfo.FileName = $FilePath
$startInfo.Arguments = ConvertTo-ArgumentString -Items $ArgumentList
$startInfo.WorkingDirectory = $resolvedWorkDir
$startInfo.UseShellExecute = $false
$startInfo.CreateNoWindow = $true
$startInfo.RedirectStandardOutput = $true
$startInfo.RedirectStandardError = $true
$startInfo.StandardOutputEncoding = $utf8NoBom
$startInfo.StandardErrorEncoding = $utf8NoBom
$process.StartInfo = $startInfo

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

$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
$stdoutText = ''
$stderrText = ''
$exitCode = 1
$stdoutBuffer = New-Object System.IO.MemoryStream
$stderrBuffer = New-Object System.IO.MemoryStream

try {
    if (-not $process.Start()) {
        throw ('进程未能启动: ' + $FilePath)
    }

    # 异步读取原始字节，避免子进程输出撑满管道缓冲区导致死锁。
    $stdoutTask = $process.StandardOutput.BaseStream.CopyToAsync($stdoutBuffer)
    $stderrTask = $process.StandardError.BaseStream.CopyToAsync($stderrBuffer)

    $process.WaitForExit()
    [void]$stdoutTask.Wait(10000)
    [void]$stderrTask.Wait(10000)
    $stdoutText = ConvertFrom-OutputBytes -Bytes $stdoutBuffer.ToArray()
    $stderrText = ConvertFrom-OutputBytes -Bytes $stderrBuffer.ToArray()
    $exitCode = $process.ExitCode
} catch {
    $stopwatch.Stop()
    Write-Output ('[CMD][ERROR] 启动或执行失败: ' + $FilePath + ' | ' + $_.Exception.Message)
    exit 1
} finally {
    $stopwatch.Stop()
    $process.Dispose()
    $stdoutBuffer.Dispose()
    $stderrBuffer.Dispose()
}

# 合并 stdout 与 stderr，保留完整原始输出。
$rawText = $stdoutText
if ($stderrText.Length -gt 0) {
    if (($rawText.Length -gt 0) -and (-not $rawText.EndsWith("`n"))) {
        $rawText = $rawText + [Environment]::NewLine
    }
    $rawText = $rawText + $stderrText
}

$lines = New-Object 'System.Collections.Generic.List[string]'
if ($rawText.Length -gt 0) {
    foreach ($oneLine in [regex]::Split($rawText, '\r\n|\n|\r')) {
        $lines.Add($oneLine)
    }
}
while (($lines.Count -gt 0) -and ($lines[$lines.Count - 1] -eq '')) {
    $lines.RemoveAt($lines.Count - 1)
}
$totalLines = $lines.Count

# 完整日志始终以 UTF-8 无 BOM 落盘。
$logWriteError = ''
try {
    [System.IO.File]::WriteAllText($logPath, $rawText, $utf8NoBom)
} catch {
    $logWriteError = $_.Exception.Message
}

$seconds = $stopwatch.Elapsed.TotalSeconds.ToString('0.00', [System.Globalization.CultureInfo]::InvariantCulture)

Write-Output ('[CMD] ' + $FilePath + ' | exit=' + $exitCode + ' | duration=' + $seconds + 's | lines=' + $totalLines + ' | log=' + $logPath)
if ($logWriteError.Length -gt 0) {
    Write-Output ('[CMD][WARN] 日志写入失败: ' + $logWriteError)
}

if ($ShowFull) {
    foreach ($oneLine in $lines) {
        Write-Output $oneLine
    }
} elseif ($exitCode -eq 0) {
    if ($totalLines -le $MaxPassLines) {
        foreach ($oneLine in $lines) {
            Write-Output $oneLine
        }
    } else {
        Write-Output ('[... 成功输出已压缩，共 ' + $totalLines + ' 行，展示末 ' + $MaxPassLines + ' 行，完整见 log ...]')
        $firstIndex = $totalLines - $MaxPassLines
        for ($i = $firstIndex; $i -lt $totalLines; $i++) {
            Write-Output $lines[$i]
        }
    }
} else {
    if ($totalLines -le $MaxFailLines) {
        foreach ($oneLine in $lines) {
            Write-Output $oneLine
        }
    } else {
        # 失败时优先抽取关键词行（最多占一半配额），其余配额留给末尾上下文。
        $keywordPattern = 'FAIL|ERROR|Exception|Traceback|Assert|失败|错误|异常'
        $keywordQuota = [int][Math]::Floor($MaxFailLines / 2)
        if ($keywordQuota -lt 1) {
            $keywordQuota = 1
        }

        $seenLines = New-Object 'System.Collections.Generic.HashSet[string]'
        $keywordLines = New-Object 'System.Collections.Generic.List[string]'

        foreach ($oneLine in $lines) {
            if ($keywordLines.Count -ge $keywordQuota) {
                break
            }
            if ($oneLine -match $keywordPattern) {
                if ($seenLines.Add($oneLine)) {
                    $keywordLines.Add($oneLine)
                }
            }
        }

        $tailQuota = $MaxFailLines - $keywordLines.Count
        $tailLines = New-Object 'System.Collections.Generic.List[string]'
        if ($tailQuota -gt 0) {
            $firstIndex = $totalLines - $tailQuota
            if ($firstIndex -lt 0) {
                $firstIndex = 0
            }
            for ($i = $firstIndex; $i -lt $totalLines; $i++) {
                $oneLine = $lines[$i]
                if ($seenLines.Add($oneLine)) {
                    $tailLines.Add($oneLine)
                }
            }
        }

        Write-Output ('[... 失败输出已压缩，共 ' + $totalLines + ' 行，关键行 ' + $keywordLines.Count + ' 行 + 末尾 ' + $tailLines.Count + ' 行，完整见 log ...]')

        if ($keywordLines.Count -gt 0) {
            Write-Output '[--- 关键行 ---]'
            foreach ($oneLine in $keywordLines) {
                Write-Output $oneLine
            }
        }
        if ($tailLines.Count -gt 0) {
            Write-Output '[--- 末尾行 ---]'
            foreach ($oneLine in $tailLines) {
                Write-Output $oneLine
            }
        }
    }
}

# 原样透传真实退出码。
exit $exitCode
