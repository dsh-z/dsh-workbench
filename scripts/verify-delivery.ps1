# verify-delivery.ps1
# P1-5 两阶段交付验收脚本（Windows PowerShell 5.1 兼容，禁用 ?? / ?: / -Parallel）
#
# 阶段一（硬校验）：
#   1) 解析任务书「# 允许改动文件白名单」，核对变更清单是否越界；
#   2) 变更清单中的 .ps1 逐一校验 UTF-8 BOM 与 PS 5.1 语法解析；
#   3) .dsh-project 不得出现在变更清单，且无 BOM、首行非空、长度 <= 60。
# 阶段二（-DispatchReview）：
#   阶段一全通过后生成 output\reviews\review-yyyyMMdd-HHmmss.md 只读 Review 任务书，
#   打印可复制的 dispatch-dsh.ps1 派发预览；-ExecuteReview 时真实执行并透传退出码。
#
# 用法：
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\verify-delivery.ps1 `
#       -PromptFile templates\scout-brief.template.md [-ChangedFiles <路径...>] `
#       [-RequireChanged] [-DispatchReview [-ExecuteReview]] `
#       [-ReviewModel workbuddy/deepseek-v4-pro]
#
# 退出码：0 全部通过；1 阶段一失败或生成失败；-ExecuteReview 时透传派发退出码。

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$PromptFile,

    [string]$WorkDir = (Get-Location).Path,

    [string[]]$ChangedFiles = @(),

    [switch]$RequireChanged,

    [switch]$DispatchReview,

    [switch]$ExecuteReview,

    [string]$ReviewModel = 'workbuddy/deepseek-v4-pro'
)

$ErrorActionPreference = 'Stop'

$script:PassCount = 0
$script:FailCount = 0

# ---------------------------------------------------------------- 输出工具

function Write-Pass {
    param([string]$Message)
    $script:PassCount = $script:PassCount + 1
    Write-Output ('[PASS] ' + $Message)
}

function Write-Fail {
    param([string]$Message)
    $script:FailCount = $script:FailCount + 1
    Write-Output ('[FAIL] ' + $Message)
}

function Write-Info {
    param([string]$Message)
    Write-Output ('[INFO] ' + $Message)
}

# ---------------------------------------------------------------- 路径工具

# 修正根路径末尾分隔符，避免子串截断少一位。
function Get-NormalizedRoot {
    param([string]$Root)

    $full = [System.IO.Path]::GetFullPath($Root)
    if (-not $full.EndsWith([string][System.IO.Path]::DirectorySeparatorChar)) {
        $full = $full + [System.IO.Path]::DirectorySeparatorChar
    }

    return $full
}

# 绝对路径转相对根目录路径；不在根目录下时原样返回绝对路径。
function Get-RelativePathToRoot {
    param(
        [string]$FullPath,
        [string]$Root
    )

    $rootFull = Get-NormalizedRoot -Root $Root
    $full = [System.IO.Path]::GetFullPath($FullPath)

    if ($full.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $full.Substring($rootFull.Length)
    }

    return $full
}

# 规范化为相对 WorkDir 的小写正斜杠路径。
function ConvertTo-NormalizedPath {
    param(
        [string]$RawPath,
        [string]$Root
    )

    if ([string]::IsNullOrWhiteSpace($RawPath)) {
        return ''
    }

    $text = $RawPath.Trim()
    $trimChars = [char[]]@(
        [char]0x0060,
        [char]0x0022,
        [char]0x0027,
        [char]0x0020,
        [char]0x0009
    )
    $text = $text.Trim($trimChars)

    $trailingChars = [char[]]@(
        [char]0x3002,
        [char]0xFF0C,
        [char]0xFF1B,
        [char]0xFF1A,
        [char]0x003A,
        [char]0x0029,
        [char]0xFF09,
        [char]0x3001
    )
    $text = $text.TrimEnd($trailingChars)
    $text = $text.TrimStart([char[]]@([char]0x0028, [char]0xFF08))

    if ($text.Length -eq 0) {
        return ''
    }

    $text = $text -replace '\\', '/'
    $text = $text -replace '/{2,}', '/'

    if (($text -match '^[A-Za-z]:/') -or $text.StartsWith('/')) {
        try {
            $osPath = $text -replace '/', '\'
            $full = [System.IO.Path]::GetFullPath($osPath)
            $text = Get-RelativePathToRoot -FullPath $full -Root $Root
            $text = $text -replace '\\', '/'
        } catch {
            return ''
        }
    }

    while ($text.StartsWith('./')) {
        $text = $text.Substring(2)
    }

    $text = $text.Trim('/')
    if ($text.Length -eq 0) {
        return ''
    }

    return $text.ToLowerInvariant()
}

# output/ 与 input/ 下的运行产物不纳入交付变更清单。
function Test-RuntimeArtifact {
    param([string]$Path)

    if (($Path -eq 'output') -or $Path.StartsWith('output/')) {
        return $true
    }
    if (($Path -eq 'input') -or $Path.StartsWith('input/')) {
        return $true
    }
    if (($Path -eq '.git') -or $Path.StartsWith('.git/')) {
        return $true
    }

    return $false
}

function Add-ChangedPath {
    param(
        [string]$RawPath,
        [System.Collections.Generic.List[string]]$Target,
        [string]$Root
    )

    $norm = ConvertTo-NormalizedPath -RawPath $RawPath -Root $Root
    if ([string]::IsNullOrWhiteSpace($norm)) {
        return
    }
    if (Test-RuntimeArtifact -Path $norm) {
        return
    }
    if (-not $Target.Contains($norm)) {
        $Target.Add($norm)
    }
}

function Get-FullPathFromRelative {
    param(
        [string]$RelativePath,
        [string]$Root
    )

    if ([System.IO.Path]::IsPathRooted($RelativePath)) {
        return ($RelativePath -replace '/', '\')
    }

    return (Join-Path $Root ($RelativePath -replace '/', '\'))
}

# ---------------------------------------------------------------- 白名单解析

function Get-WhitelistInfo {
    param([string]$FilePath)

    $result = [pscustomobject]@{
        Found    = $false
        NoChange = $false
        Entries  = @()
        Error    = ''
    }

    if (-not [System.IO.File]::Exists($FilePath)) {
        $result.Error = '任务书不存在: ' + $FilePath
        return $result
    }

    try {
        $content = [System.IO.File]::ReadAllText($FilePath, [System.Text.Encoding]::UTF8)
        $content = $content.TrimStart([char]0xFEFF)
    } catch {
        $result.Error = '任务书读取失败: ' + $_.Exception.Message
        return $result
    }

    $lines = @($content -split '\r\n|\n|\r')
    $headingPattern = '^#\s+允许改动文件白名单\s*$'
    $startIndex = -1

    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match $headingPattern) {
            $startIndex = $i
            break
        }
    }

    if ($startIndex -lt 0) {
        $result.Error = '缺少章节: # 允许改动文件白名单'
        return $result
    }

    $endIndex = $lines.Count - 1
    for ($j = $startIndex + 1; $j -lt $lines.Count; $j++) {
        if ($lines[$j] -match '^#\s+') {
            $endIndex = $j - 1
            break
        }
    }

    $entries = New-Object 'System.Collections.Generic.List[string]'
    $skipWords = @('新建', '修改', '覆写', '删除', '新增', '写入', '创建', '更新')

    for ($i = $startIndex + 1; $i -le $endIndex; $i++) {
        $line = $lines[$i]
        if ([string]::IsNullOrWhiteSpace($line)) {
            continue
        }

        $trim = $line.Trim()

        if ($trim -match '^[-*+]\s+') {
            $item = $trim -replace '^[-*+]\s+', ''

            if ($item -match '^\s*无改动') {
                $result.NoChange = $true
                continue
            }

            $candidate = ''
            $match = [System.Text.RegularExpressions.Regex]::Match($item, '`([^`]+)`')

            if ($match.Success) {
                $candidate = $match.Groups[1].Value
            } else {
                $tokens = @($item -split '\s+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
                $tokenIndex = 0
                while (($tokenIndex -lt $tokens.Count) -and ($skipWords -contains $tokens[$tokenIndex])) {
                    $tokenIndex = $tokenIndex + 1
                }
                if ($tokenIndex -lt $tokens.Count) {
                    $candidate = $tokens[$tokenIndex]
                }
            }

            $norm = ConvertTo-NormalizedPath -RawPath $candidate -Root $WorkDir
            if (-not [string]::IsNullOrWhiteSpace($norm)) {
                if (-not $entries.Contains($norm)) {
                    $entries.Add($norm)
                }
            }
        } else {
            if ($trim.Contains('无改动')) {
                $result.NoChange = $true
            }
        }
    }

    $result.Found = $true
    $result.Entries = @($entries)
    return $result
}

function Test-WhitelistHit {
    param(
        [string]$Path,
        [string[]]$Entries
    )

    foreach ($entry in @($Entries)) {
        if ([string]::IsNullOrWhiteSpace($entry)) {
            continue
        }
        if ($entry -eq $Path) {
            return $true
        }
        if ($Path.StartsWith($entry + '/', [System.StringComparison]::Ordinal)) {
            return $true
        }
    }

    return $false
}

# ---------------------------------------------------------------- git 变更解析

# 还原 git 引号路径中的 C 风格八进制转义（core.quotepath 默认开启时非 ASCII 路径被转义）。
function ConvertFrom-GitQuotedPath {
    param([string]$Text)

    $bytes = New-Object 'System.Collections.Generic.List[byte]'
    $index = 0

    while ($index -lt $Text.Length) {
        $ch = $Text[$index]

        if (($ch -eq [char]0x005C) -and (($index + 1) -lt $Text.Length)) {
            $next = $Text[$index + 1]

            if (($next -ge [char]0x0030) -and ($next -le [char]0x0037) -and (($index + 3) -lt $Text.Length)) {
                $oct = $Text.Substring($index + 1, 3)
                if ($oct -match '^[0-7]{3}$') {
                    $bytes.Add([System.Convert]::ToByte($oct, 8))
                    $index = $index + 4
                    continue
                }
            }

            switch ([string]$next) {
                'n' { $bytes.Add(10) }
                't' { $bytes.Add(9) }
                'r' { $bytes.Add(13) }
                'a' { $bytes.Add(7) }
                'b' { $bytes.Add(8) }
                'f' { $bytes.Add(12) }
                'v' { $bytes.Add(11) }
                '"' { $bytes.Add(34) }
                '\' { $bytes.Add(92) }
                default { $bytes.Add([byte][int][char]$next) }
            }

            $index = $index + 2
            continue
        }

        if ([int]$ch -lt 128) {
            $bytes.Add([byte][int]$ch)
        } else {
            foreach ($encoded in [System.Text.Encoding]::UTF8.GetBytes([string]$ch)) {
                $bytes.Add($encoded)
            }
        }

        $index = $index + 1
    }

    return [System.Text.Encoding]::UTF8.GetString($bytes.ToArray())
}

function Get-GitChangedFiles {
    param([string]$Root)

    $lines = @()
    $gitRaw = @()
    $gitExitCode = -1
    $savedEap = $ErrorActionPreference

    # git 可能把 warning 等提示写到 stderr；在 EAP=Stop 下原生命令的 stderr 会被
    # 包装成 ErrorRecord（RemoteException）抛出，故局部降级为 Continue 并手动判定退出码。
    try {
        $ErrorActionPreference = 'Continue'
        $gitRaw = @(& git -C $Root status --porcelain 2>&1)
        $gitExitCode = $LASTEXITCODE
    } catch {
        return $null
    } finally {
        $ErrorActionPreference = $savedEap
    }

    if (($null -eq $gitExitCode) -or ($gitExitCode -ne 0)) {
        return $null
    }

    # 2>&1 会把 stderr 混入成功流，这里过滤掉 ErrorRecord，只保留正常字符串行。
    foreach ($rawItem in $gitRaw) {
        if ($rawItem -is [System.Management.Automation.ErrorRecord]) {
            continue
        }
        $lines = $lines + [string]$rawItem
    }

    $result = New-Object 'System.Collections.Generic.List[string]'

    foreach ($line in $lines) {
        if ([string]::IsNullOrWhiteSpace($line)) {
            continue
        }
        if ($line.Length -le 3) {
            continue
        }

        $path = $line.Substring(3).Trim()
        $arrow = $path.IndexOf(' -> ', [System.StringComparison]::Ordinal)
        if ($arrow -ge 0) {
            $path = $path.Substring($arrow + 4).Trim()
        }

        if (($path.Length -ge 2) -and $path.StartsWith('"') -and $path.EndsWith('"')) {
            $path = ConvertFrom-GitQuotedPath -Text $path.Substring(1, $path.Length - 2)
        }

        $norm = ConvertTo-NormalizedPath -RawPath $path -Root $Root
        if ([string]::IsNullOrWhiteSpace($norm)) {
            continue
        }
        if (Test-RuntimeArtifact -Path $norm) {
            continue
        }
        if (-not $result.Contains($norm)) {
            $result.Add($norm)
        }
    }

    return @($result)
}

# ---------------------------------------------------------------- 命令格式化

function Format-CommandArg {
    param([string]$Value)

    if ([string]::IsNullOrEmpty($Value)) {
        return '""'
    }
    if ($Value -match '[\s"]') {
        return '"' + ($Value -replace '"', '\"') + '"'
    }

    return $Value
}

# ---------------------------------------------------------------- 主流程：路径准备

try {
    if ([string]::IsNullOrWhiteSpace($WorkDir)) {
        $WorkDir = (Get-Location).Path
    }
    if (-not [System.IO.Path]::IsPathRooted($WorkDir)) {
        $WorkDir = Join-Path (Get-Location).Path $WorkDir
    }
    $WorkDir = [System.IO.Path]::GetFullPath($WorkDir)
} catch {
    Write-Fail ('WorkDir 解析失败: ' + $_.Exception.Message)
    exit 1
}

if (-not [System.IO.Directory]::Exists($WorkDir)) {
    Write-Fail ('工作目录不存在: ' + $WorkDir)
    exit 1
}

$promptFullPath = $PromptFile
if (-not [System.IO.Path]::IsPathRooted($promptFullPath)) {
    $candidate = Join-Path (Get-Location).Path $promptFullPath
    if ([System.IO.File]::Exists($candidate)) {
        $promptFullPath = $candidate
    } else {
        $promptFullPath = Join-Path $WorkDir $promptFullPath
    }
}
$promptFullPath = [System.IO.Path]::GetFullPath($promptFullPath)

Write-Output '============================================================'
Write-Output ' 反重力指挥 DSH · 交付验收（阶段一硬校验 + 阶段二 Review 预览）'
Write-Output (' WorkDir   : ' + $WorkDir)
Write-Output (' PromptFile: ' + $promptFullPath)
Write-Output (' 当前 PS 版本: ' + $PSVersionTable.PSVersion.ToString())
Write-Output '============================================================'

# ---------------------------------------------------------------- 阶段一：白名单

Write-Output ''
Write-Output '[阶段一] 白名单与越界核对'

$whitelist = Get-WhitelistInfo -FilePath $promptFullPath

if ($whitelist.Error.Length -gt 0) {
    Write-Fail $whitelist.Error
} else {
    Write-Pass ('白名单章节已解析: ' + @($whitelist.Entries).Count + ' 个路径')
}

if ($whitelist.Found -and (-not $whitelist.NoChange) -and (@($whitelist.Entries).Count -eq 0)) {
    Write-Fail '白名单章节存在但未解析到任何文件路径'
}

if ($whitelist.NoChange) {
    Write-Pass '白名单声明「无改动」（只读任务）'
}

$changed = New-Object 'System.Collections.Generic.List[string]'

if ($PSBoundParameters.ContainsKey('ChangedFiles')) {
    foreach ($item in @($ChangedFiles)) {
        if ($null -eq $item) {
            continue
        }
        $text = ([string]$item).Trim()
        # 兼容 cmd /c 下 @() 作为字面量 token 传入的情况。
        if (($text.Length -eq 0) -or ($text -eq '@()') -or ($text -eq '@( )')) {
            continue
        }
        Add-ChangedPath -RawPath $text -Target $changed -Root $WorkDir
    }
    Write-Info ('使用显式 -ChangedFiles，解析出 ' + $changed.Count + ' 个变更文件')
} else {
    $gitChanged = Get-GitChangedFiles -Root $WorkDir
    if ($null -eq $gitChanged) {
        Write-Fail '无法读取 git status --porcelain（WorkDir 不是有效 Git 仓库或 git 不可用）'
    } else {
        foreach ($item in @($gitChanged)) {
            if (-not $changed.Contains($item)) {
                $changed.Add($item)
            }
        }
        Write-Info ('使用 git status --porcelain，解析出 ' + $changed.Count + ' 个变更文件（已忽略 output/ 与 input/）')
    }
}

if ($RequireChanged -and ($changed.Count -eq 0)) {
    Write-Fail '-RequireChanged 已开启，但变更清单为空'
} elseif ($RequireChanged) {
    Write-Pass ('-RequireChanged 已满足，变更文件 ' + $changed.Count + ' 个')
}

$whitelistReady = ($whitelist.Found -and (-not $whitelist.NoChange))

if ($whitelist.NoChange -and ($changed.Count -gt 0)) {
    Write-Fail ('白名单声明「无改动」但检测到 ' + $changed.Count + ' 个变更文件（越界）: ' + ($changed -join ', '))
} elseif ($changed.Count -eq 0) {
    Write-Pass '变更清单为空，无越界风险'
} elseif ($whitelistReady) {
    $outOfBounds = New-Object 'System.Collections.Generic.List[string]'

    foreach ($item in $changed) {
        if (Test-WhitelistHit -Path $item -Entries @($whitelist.Entries)) {
            Write-Pass ('白名单命中: ' + $item)
        } else {
            $outOfBounds.Add($item)
        }
    }

    if ($outOfBounds.Count -gt 0) {
        Write-Fail ('白名单越界文件 ' + $outOfBounds.Count + ' 个: ' + ($outOfBounds -join ', '))
    } else {
        Write-Pass ('全部 ' + $changed.Count + ' 个变更文件均在白名单内')
    }
}

# ---------------------------------------------------------------- 阶段一：.ps1 守门

Write-Output ''
Write-Output '[阶段一] .ps1 文件 UTF-8 BOM 与 PS 5.1 语法守门'

$psChanged = @($changed | Where-Object { $_.EndsWith('.ps1', [System.StringComparison]::OrdinalIgnoreCase) })

if ($psChanged.Count -eq 0) {
    Write-Pass '变更清单无 .ps1 文件，跳过脚本守门'
}

foreach ($relPath in $psChanged) {
    $fullPath = Get-FullPathFromRelative -RelativePath $relPath -Root $WorkDir

    if (-not [System.IO.File]::Exists($fullPath)) {
        Write-Pass ($relPath + ' 不存在（已删除），跳过编码与语法校验')
        continue
    }

    $bomOk = $false
    try {
        $bytes = [System.IO.File]::ReadAllBytes($fullPath)
        if ($bytes.Length -ge 3) {
            $bomOk = (($bytes[0] -eq 0xEF) -and ($bytes[1] -eq 0xBB) -and ($bytes[2] -eq 0xBF))
        }
    } catch {
        Write-Fail ($relPath + ' 读取失败: ' + $_.Exception.Message)
    }

    if ($bomOk) {
        Write-Pass ($relPath + ' UTF-8 BOM 正常（EF BB BF）')
    } else {
        Write-Fail ($relPath + ' 缺少 UTF-8 BOM（EF BB BF）')
    }

    $parseOk = $false
    $parseErrorText = ''
    try {
        $tokens = $null
        $parseErrors = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile(
            $fullPath,
            [ref]$tokens,
            [ref]$parseErrors
        )

        if (($null -eq $parseErrors) -or (@($parseErrors).Count -eq 0)) {
            $parseOk = $true
        } else {
            $parseErrorText = (@($parseErrors | ForEach-Object { $_.Message }) -join ' | ')
        }
    } catch {
        $parseErrorText = $_.Exception.Message
    }

    if ($parseOk) {
        Write-Pass ($relPath + ' PS 5.1 语法解析通过')
    } else {
        Write-Fail ($relPath + ' 语法解析失败: ' + $parseErrorText)
    }
}

# ---------------------------------------------------------------- 阶段一：锚点保护

Write-Output ''
Write-Output '[阶段一] .dsh-project 只读锚点保护'

$anchorRel = '.dsh-project'
$anchorInChanges = $false
foreach ($item in $changed) {
    if ($item -eq $anchorRel) {
        $anchorInChanges = $true
    }
}

if ($anchorInChanges) {
    Write-Fail '.dsh-project 出现在变更清单（锚点只读保护被破坏）'
} else {
    Write-Pass '.dsh-project 不在变更清单内'
}

$anchorFullPath = Join-Path $WorkDir '.dsh-project'

if ([System.IO.File]::Exists($anchorFullPath)) {
    $anchorBytes = [System.IO.File]::ReadAllBytes($anchorFullPath)
    $anchorHasBom = (($anchorBytes.Length -ge 3) -and
        ($anchorBytes[0] -eq 0xEF) -and
        ($anchorBytes[1] -eq 0xBB) -and
        ($anchorBytes[2] -eq 0xBF))

    if ($anchorHasBom) {
        Write-Fail '.dsh-project 含 UTF-8 BOM（要求无 BOM）'
    } else {
        Write-Pass '.dsh-project 无 BOM'
    }

    $anchorText = [System.IO.File]::ReadAllText($anchorFullPath, [System.Text.Encoding]::UTF8)
    $anchorText = $anchorText.TrimStart([char]0xFEFF)
    $anchorLines = @($anchorText -split '\r\n|\n|\r')
    $anchorFirstLine = ''
    if ($anchorLines.Count -gt 0) {
        $anchorFirstLine = $anchorLines[0].Trim()
    }

    if ([string]::IsNullOrWhiteSpace($anchorFirstLine)) {
        Write-Fail '.dsh-project 首行为空'
    } else {
        Write-Pass ('.dsh-project 首行非空: ' + $anchorFirstLine)
    }

    if ($anchorFirstLine.Length -gt 60) {
        Write-Fail ('.dsh-project 首行超长: ' + $anchorFirstLine.Length + ' > 60')
    } else {
        Write-Pass ('.dsh-project 首行长度合规: ' + $anchorFirstLine.Length + ' <= 60')
    }
} else {
    Write-Pass '.dsh-project 不存在，跳过锚点属性校验'
}

# ---------------------------------------------------------------- 阶段一结论

Write-Output ''

if ($script:FailCount -gt 0) {
    Write-Output ('[SUMMARY] 阶段一未通过：' + $script:FailCount + ' 项失败，' + $script:PassCount + ' 项通过')
    exit 1
}

Write-Pass ('阶段一通过：' + $script:PassCount + ' 项检查全部通过')

# ---------------------------------------------------------------- 阶段二：Review 预览

if (-not $DispatchReview) {
    Write-Output ''
    Write-Output '[SUMMARY] 交付验收通过（阶段一）'
    exit 0
}

Write-Output ''
Write-Output '[阶段二] 生成跨模型只读 Review 任务书'

$reviewDir = Join-Path $WorkDir 'output\reviews'
try {
    if (-not [System.IO.Directory]::Exists($reviewDir)) {
        [void][System.IO.Directory]::CreateDirectory($reviewDir)
    }
} catch {
    Write-Fail ('无法创建 Review 目录: ' + $_.Exception.Message)
    Write-Output ('[SUMMARY] 阶段二失败：' + $script:FailCount + ' 项失败')
    exit 1
}

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$reviewPath = Join-Path $reviewDir ('review-' + $stamp + '.md')
$collision = 1
while ([System.IO.File]::Exists($reviewPath)) {
    $reviewPath = Join-Path $reviewDir ('review-' + $stamp + '-' + $collision + '.md')
    $collision = $collision + 1
}

$diffStatText = ''
$diffRaw = @()
$diffExitCode = -1
$diffSavedEap = $ErrorActionPreference

# 与 Get-GitChangedFiles 同理：EAP=Stop 下 git 的 stderr 会抛 RemoteException，
# 这里同样局部降级为 Continue、过滤 ErrorRecord，并仍以退出码判定成败。
try {
    $ErrorActionPreference = 'Continue'
    $diffRaw = @(& git -C $WorkDir diff --stat 2>&1)
    $diffExitCode = $LASTEXITCODE
} catch {
    $diffRaw = @()
    $diffExitCode = -1
} finally {
    $ErrorActionPreference = $diffSavedEap
}

if ($diffExitCode -eq 0) {
    $diffLines = New-Object 'System.Collections.Generic.List[string]'
    foreach ($diffItem in $diffRaw) {
        if ($diffItem -is [System.Management.Automation.ErrorRecord]) {
            continue
        }
        $diffLines.Add([string]$diffItem)
    }
    $diffStatText = (($diffLines) -join "`r`n").Trim()
}

if ([string]::IsNullOrWhiteSpace($diffStatText)) {
    if ($changed.Count -gt 0) {
        $diffStatText = 'git diff 无输出，以下为变更文件清单:' + "`r`n" +
            (($changed | ForEach-Object { '- ' + $_ }) -join "`r`n")
    } else {
        $diffStatText = 'git diff 无输出，显式变更清单为空。'
    }
}

$reviewLines = New-Object 'System.Collections.Generic.List[string]'
$reviewLines.Add('# 任务目标')
$reviewLines.Add('')
$reviewLines.Add('以只读方式复核本次交付改动：先判断是否与任务规格对齐，再找出代码质量缺陷。')
$reviewLines.Add('仅输出复核回执，不修改任何文件，不粘贴整文件原文。')
$reviewLines.Add('')
$reviewLines.Add('# 允许改动文件白名单')
$reviewLines.Add('')
$reviewLines.Add('无改动（只读复核）。')
$reviewLines.Add('')
$reviewLines.Add('# 复核对象')
$reviewLines.Add('')
$reviewLines.Add('- 工作区: ' + $WorkDir)
$reviewLines.Add('- 变更文件数: ' + $changed.Count)
if ($changed.Count -gt 0) {
    foreach ($item in $changed) {
        $reviewLines.Add('- 变更: ' + $item)
    }
}
$reviewLines.Add('')
$reviewLines.Add('差异统计:')
$reviewLines.Add('')
$reviewLines.Add('```text')
foreach ($line in @($diffStatText -split '\r?\n')) {
    $reviewLines.Add($line)
}
$reviewLines.Add('```')
$reviewLines.Add('')
$reviewLines.Add('# 勘察内容与输出要求')
$reviewLines.Add('')
$reviewLines.Add('按以下两段复核，结论必须附 路径:行号 证据：')
$reviewLines.Add('')
$reviewLines.Add('1. 规格对齐：改动是否覆盖任务目标与验收要求，是否存在遗漏、越界或与规格冲突。')
$reviewLines.Add('2. 代码质量缺陷：逻辑错误、边界条件、异常处理、PowerShell 5.1 兼容性、可维护性风险。')
$reviewLines.Add('')
$reviewLines.Add('只读复核，不执行写操作、不安装依赖、不运行构建或测试。')
$reviewLines.Add('')
$reviewLines.Add('# 禁止触碰边界')
$reviewLines.Add('')
$reviewLines.Add('- 严禁任何写入、删除、重命名、格式化。')
$reviewLines.Add('- 严禁修改工作区内任何文件，只输出复核回执。')
$reviewLines.Add('- 严禁安装依赖、运行构建或测试、访问工作区外路径。')
$reviewLines.Add('- 越界即停，回执说明原因。')
$reviewLines.Add('')
$reviewLines.Add('# 回执要求')
$reviewLines.Add('')
$reviewLines.Add('1. 规格对齐：通过或不通过，列出差异与证据。')
$reviewLines.Add('2. 代码质量缺陷：按严重度列出问题与 路径:行号。')
$reviewLines.Add('3. 阻塞点：无则写「无」。')
$reviewLines.Add('4. 总输出不超过 30 行，不复述任务书，不粘贴整文件。')

$reviewContent = ($reviewLines -join "`r`n") + "`r`n"
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

try {
    [System.IO.File]::WriteAllText($reviewPath, $reviewContent, $utf8NoBom)
} catch {
    Write-Fail ('Review 任务书写入失败: ' + $_.Exception.Message)
    Write-Output ('[SUMMARY] 阶段二失败：' + $script:FailCount + ' 项失败')
    exit 1
}

$reviewRelPath = Get-RelativePathToRoot -FullPath $reviewPath -Root $WorkDir
$reviewRelPath = $reviewRelPath -replace '/', '\'
Write-Info ('已生成只读 Review 任务书: ' + $reviewPath)

# 实读回验：确认落盘的 Review 任务书确为 UTF-8 无 BOM，且无残留的中文尖括号占位符。
$reviewBytes = $null
$reviewReadError = ''
try {
    $reviewBytes = [System.IO.File]::ReadAllBytes($reviewPath)
} catch {
    $reviewReadError = $_.Exception.Message
}

$reviewHasBom = $true
$reviewHasChinesePlaceholder = $true

if ($null -ne $reviewBytes) {
    if ($reviewBytes.Length -lt 3) {
        $reviewHasBom = $false
    } else {
        $reviewHasBom = (($reviewBytes[0] -eq 0xEF) -and ($reviewBytes[1] -eq 0xBB) -and ($reviewBytes[2] -eq 0xBF))
    }

    $reviewText = $utf8NoBom.GetString($reviewBytes)
    if (($reviewText.Length -gt 0) -and ($reviewText[0] -eq [char]0xFEFF)) {
        $reviewText = $reviewText.Substring(1)
    }
    $reviewHasChinesePlaceholder = [System.Text.RegularExpressions.Regex]::IsMatch(
        $reviewText,
        '<[^>\r\n]*[\u4e00-\u9fff][^>\r\n]*>'
    )
}

if ($null -eq $reviewBytes) {
    Write-Fail ('Review 任务书回读失败: ' + $reviewReadError)
} elseif ($reviewHasBom) {
    Write-Fail 'Review 任务书回读发现 UTF-8 BOM（EF BB BF），应为无 BOM'
} elseif ($reviewHasChinesePlaceholder) {
    Write-Fail 'Review 任务书回读发现中文尖括号占位符（<...>），须替换为实际内容'
} else {
    Write-Pass 'Review 任务书回读通过：UTF-8 无 BOM，且未包含中文尖括号占位符'
}

$dispatchPath = Join-Path $PSScriptRoot 'dispatch-dsh.ps1'
if (-not [System.IO.File]::Exists($dispatchPath)) {
    Write-Fail ('派发脚本不存在: ' + $dispatchPath)
    Write-Output ('[SUMMARY] 阶段二失败：' + $script:FailCount + ' 项失败')
    exit 1
}

$reviewTitle = '交付二线只读复核-' + $stamp
$previewParts = @(
    'powershell',
    '-NoProfile',
    '-ExecutionPolicy', 'Bypass',
    '-File', (Format-CommandArg -Value (Join-Path $WorkDir 'scripts\dispatch-dsh.ps1')),
    '-PromptFile', (Format-CommandArg -Value $reviewRelPath),
    '-Title', (Format-CommandArg -Value $reviewTitle),
    '-WorkDir', (Format-CommandArg -Value $WorkDir),
    '-Provider', 'magpie',
    '-Mode', 'read-only',
    '-Model', $ReviewModel,
    '-ReasoningEffort', 'low',
    '-TimeoutSec', '600'
)
$previewCommand = ($previewParts -join ' ')

Write-Output ''
Write-Output '[PREVIEW] 在 WorkDir 下复制以下命令派发跨模型只读 Review：'
Write-Output $previewCommand
Write-Output ''

if (-not $ExecuteReview) {
    Write-Output '[SUMMARY] 交付验收通过（阶段一 + Review 预览，未执行派发）'
    exit 0
}

Write-Info '检测到 -ExecuteReview，开始执行派发命令（退出码将原样透传）'

$dispatchExitCode = 0
try {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $dispatchPath `
        -PromptFile $reviewPath `
        -Title $reviewTitle `
        -WorkDir $WorkDir `
        -Mode read-only `
        -Model $ReviewModel `
        -ReasoningEffort low `
        -TimeoutSec 600

    if ($null -eq $LASTEXITCODE) {
        $dispatchExitCode = 0
    } else {
        $dispatchExitCode = [int]$LASTEXITCODE
    }
} catch {
    Write-Fail ('派发执行异常: ' + $_.Exception.Message)
    $dispatchExitCode = 1
}

if ($dispatchExitCode -eq 0) {
    Write-Pass 'Review 派发执行完成（exit 0）'
    Write-Output '[SUMMARY] 交付验收通过（含 Review 派发）'
} else {
    Write-Fail ('Review 派发执行失败（exit ' + $dispatchExitCode + '）')
    Write-Output ('[SUMMARY] 阶段二失败：派发退出码 ' + $dispatchExitCode)
}

exit $dispatchExitCode
