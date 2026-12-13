<#
    build-repomap.ps1 — 轻量项目骨架地图生成器 (P0-2)
    -----------------------------------------------------
    运行时按行读取目标文件，零 token 抽取目录文件、函数/参数签名与精确行号，
    生成受 MaxLines 预算控制的 output/repomap.md。
    兼容 Windows PowerShell 5.1（不含 ??、?:、-Parallel）。
#>

param(
    [string]$WorkDir = (Get-Location).Path,
    [string]$OutFile = "",
    [string[]]$IncludeDirs = @(),
    [ValidateRange(20, 2000)][int]$MaxLines = 200,
    [switch]$StdoutOnly
)

$ErrorActionPreference = 'Stop'

# 固定忽略目录
$script:IgnoreDirs = @(
    '.git', 'node_modules', 'output', 'bin', 'obj',
    'input', 'dist', 'build', '.ai-memory', '__pycache__', '.venv'
)

# 需要抽取符号的扩展名
$script:TargetExts = @(
    '.ps1', '.psm1', '.md', '.py', '.js', '.ts',
    '.tsx', '.go', '.java', '.kt', '.cs'
)

# 收集结果：相对路径 + 绝对路径
$script:Collected = [System.Collections.Generic.List[object]]::new()

function Add-TargetFiles {
    param(
        [string]$Dir,
        [string]$RelPrefix
    )

    $items = @(Get-ChildItem -LiteralPath $Dir -Force -ErrorAction SilentlyContinue)
    foreach ($item in $items) {
        if ($RelPrefix -ne '') {
            $rel = "$RelPrefix\$($item.Name)"
        } else {
            $rel = $item.Name
        }

        if ($item.PSIsContainer) {
            if ($script:IgnoreDirs -contains $item.Name) { continue }
            Add-TargetFiles -Dir $item.FullName -RelPrefix $rel
        }
        else {
            $ext = $item.Extension.ToLowerInvariant()
            if ($script:TargetExts -contains $ext) {
                $script:Collected.Add([pscustomobject]@{
                    RelPath  = $rel
                    FullPath = $item.FullName
                })
            }
        }
    }
}

# ---------- 主流程 ----------
if ([string]::IsNullOrWhiteSpace($WorkDir)) {
    Write-Output '[FAIL] 参数 -WorkDir 不能为空，请传入有效的项目目录。'
    exit 1
}

$workDirExists = $false
try {
    $workDirExists = [System.IO.Directory]::Exists($WorkDir)
} catch {
    $workDirExists = $false
}
if (-not $workDirExists) {
    Write-Output ('[FAIL] 工作目录不存在或不是有效目录: ' + $WorkDir + '，请检查 -WorkDir 后重试。')
    exit 1
}

$WorkDir = [System.IO.Path]::GetFullPath($WorkDir)

if ($OutFile -eq '') {
    $OutFile = Join-Path $WorkDir 'output\repomap.md'
} else {
    $OutFile = [System.IO.Path]::GetFullPath($OutFile)
}

if ($IncludeDirs.Count -eq 0) {
    Add-TargetFiles -Dir $WorkDir -RelPrefix ''
}
else {
    foreach ($d in $IncludeDirs) {
        if ([System.IO.Path]::IsPathRooted($d)) {
            $full = $d
        } else {
            $full = Join-Path $WorkDir $d
        }
        Add-TargetFiles -Dir $full -RelPrefix ''
    }
}

$sorted = @($script:Collected | Sort-Object -Property RelPath)
$fileCount = $sorted.Count

$outLines = [System.Collections.Generic.List[string]]::new()
$ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')

# 3 行头部：标题、时间、扫描文件数/预算上限
$outLines.Add('# Repository Map')
$outLines.Add("生成时间: $ts")
$outLines.Add("扫描文件数: $fileCount | 预算上限: $MaxLines 行")

$truncated = $false

foreach ($f in $sorted) {
    $fullPath = [string]$f.FullPath
    $relPath  = [string]$f.RelPath
    $ext      = [System.IO.Path]::GetExtension($fullPath).ToLowerInvariant()

    # 1-based 行号遍历，同时统计行数与符号
    $lines = @([System.IO.File]::ReadAllLines($fullPath))
    $lineCount = $lines.Count
    $sigs = [System.Collections.Generic.List[string]]::new()

    for ($i = 0; $i -lt $lines.Count; $i++) {
        $lineNo = $i + 1
        $line   = $lines[$i]

        if ($ext -eq '.ps1' -or $ext -eq '.psm1') {
            if ($line -match '^\s*param\s*\(') {
                $sigs.Add("L$($lineNo): param(...)")
            }
            if ($line -match '^\s*function\s+([A-Za-z0-9_-]+)') {
                $sigs.Add("L$($lineNo): function $($Matches[1])")
            }
        }
        elseif ($ext -eq '.md') {
            if ($line -match '^(#{1,2})\s+(.+)$') {
                $sigs.Add("L$($lineNo): $($Matches[2])")
            }
        }
        else {
            if ($line -match '^\s*(export\s+)?(async\s+)?(class|def|function|func|interface)\s+[A-Za-z0-9_]+') {
                $sigs.Add("L$($lineNo): $($line.Trim())")
            }
        }
    }

    # 标题行
    $outLines.Add("## $relPath ($lineCount 行)")
    if ($outLines.Count -ge ($MaxLines - 1)) { $truncated = $true; break }

    # 符号行，逐行追加，超限即截断
    foreach ($sig in $sigs) {
        $outLines.Add("- $sig")
        if ($outLines.Count -ge ($MaxLines - 1)) { $truncated = $true; break }
    }

    if ($truncated) { break }
}

if ($truncated) {
    $outLines.Add("> [... 已达 $MaxLines 行预算上限，其余内容已省略 ...]")
}

# ---------- 输出 ----------
if ($StdoutOnly) {
    foreach ($l in $outLines) { Write-Output $l }
}
else {
    $outDir = Split-Path -Parent $OutFile
    if (-not (Test-Path -LiteralPath $outDir)) {
        New-Item -ItemType Directory -Path $outDir -Force | Out-Null
    }

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllLines($OutFile, $outLines.ToArray(), $utf8NoBom)

    Write-Output "扫描文件数: $fileCount"
    Write-Output "输出行数: $($outLines.Count)"
    Write-Output "输出路径: $OutFile"
}

exit 0
