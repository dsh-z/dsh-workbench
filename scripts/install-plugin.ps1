# install-plugin.ps1
# 一键把本仓库的 Antigravity 插件结构安装到用户配置目录（Windows PowerShell 5.1 兼容）。
# 本文件必须保存为 UTF-8 with BOM，否则 PS 5.1 会把中文注释解析成乱码并报语法错误。
#
# 用法：
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\install-plugin.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\install-plugin.ps1 -TargetDir D:\plugins\dsh-workbench
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\install-plugin.ps1 -Clean
#
# 安装结果：
#   <TargetDir>\plugin.json、mcp_config.json、README.md、rules\AGENTS.md、skills\dsh-workbench\SKILL.md
#   <TargetDir>\mcp\server.mjs、<TargetDir>\mcp\app.html
#   <TargetDir>\skills\dsh-workbench\scripts\*.ps1（不含本安装脚本）
#   <TargetDir>\skills\dsh-workbench\templates\*.md
#
# 安装后校验：plugin.json 可解析且字段合规、mcp_config.json 含 dsh-workbench 且 MCP App 文件无 BOM、
# .md 无 BOM、.ps1 有 BOM 并通过 PS 5.1 语法解析；存在 node 时额外执行 node --check。

[CmdletBinding()]
param(
    [string]$TargetDir = (Join-Path $env:USERPROFILE '.gemini\config\plugins\dsh-workbench'),
    [switch]$Clean
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------- 通用工具

function Write-Step {
    param([string]$Message)
    Write-Output ('[INFO] ' + $Message)
}

function Write-Pass {
    param([string]$Message)
    Write-Output ('[PASS] ' + $Message)
}

function Stop-Install {
    param([string]$Message)
    Write-Output ('[FAIL] ' + $Message)
    exit 1
}

function Get-NormalizedPath {
    param([string]$Path)

    if (-not [System.IO.Path]::IsPathRooted($Path)) {
        $Path = Join-Path (Get-Location).Path $Path
    }

    $full = [System.IO.Path]::GetFullPath($Path)
    $root = [System.IO.Path]::GetPathRoot($full)

    if ($full.Length -gt $root.Length) {
        $full = $full.TrimEnd([char[]]@('\', '/'))
    }

    return $full
}

function Test-FileHasUtf8Bom {
    param([string]$Path)

    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if (($bytes.Length -ge 3) -and ($bytes[0] -eq 0xEF) -and ($bytes[1] -eq 0xBB) -and ($bytes[2] -eq 0xBF)) {
        return $true
    }

    return $false
}

function Test-FileIsUtf8NoBom {
    param([string]$Path)

    try {
        $bytes = [System.IO.File]::ReadAllBytes($Path)
        if (($bytes.Length -ge 3) -and ($bytes[0] -eq 0xEF) -and ($bytes[1] -eq 0xBB) -and ($bytes[2] -eq 0xBF)) {
            return [pscustomobject]@{
                Ok     = $false
                Reason = '存在 UTF-8 BOM'
            }
        }

        $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
        $null = $strictUtf8.GetString($bytes)

        return [pscustomobject]@{
            Ok     = $true
            Reason = ''
        }
    } catch {
        return [pscustomobject]@{
            Ok     = $false
            Reason = '不是合法的 UTF-8 文本: ' + $_.Exception.Message
        }
    }
}

# 当前进程是 PS 5.1 时直接用自带解析器；否则调用 Windows PowerShell 5.1 子进程复核。
function Test-Ps51Syntax {
    param([string]$Path)

    if ($PSVersionTable.PSVersion.Major -eq 5) {
        $tokens = $null
        $parseErrors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$parseErrors)

        if ($null -eq $parseErrors) {
            return $true
        }

        return (@($parseErrors).Count -eq 0)
    }

    $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not [System.IO.File]::Exists($windowsPowerShell)) {
        return $false
    }

    $previousParseFile = $env:DSH_PLUGIN_PARSE_FILE
    $env:DSH_PLUGIN_PARSE_FILE = $Path

    $parserScript = @'
$tokens = $null
$parseErrors = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($env:DSH_PLUGIN_PARSE_FILE, [ref]$tokens, [ref]$parseErrors)
if (($null -ne $parseErrors) -and (@($parseErrors).Count -gt 0)) {
    Write-Output ([string]$parseErrors[0].Message)
    exit 1
}
exit 0
'@

    $parseExitCode = 1
    try {
        $null = & $windowsPowerShell -NoProfile -ExecutionPolicy Bypass -Command $parserScript 2>&1
        $parseExitCode = $LASTEXITCODE
    } catch {
        $parseExitCode = 1
    } finally {
        if ($null -eq $previousParseFile) {
            Remove-Item Env:\DSH_PLUGIN_PARSE_FILE -ErrorAction SilentlyContinue
        } else {
            $env:DSH_PLUGIN_PARSE_FILE = $previousParseFile
        }
    }

    return ($parseExitCode -eq 0)
}

# ---------------------------------------------------------------- 路径与安全校验

$repoRoot = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($repoRoot)) {
    Stop-Install '无法定位仓库根目录（PSScriptRoot 为空）。'
}

$pluginRoot = Join-Path $repoRoot 'plugin'
if (-not [System.IO.Directory]::Exists($pluginRoot)) {
    Stop-Install ('插件源目录不存在: ' + $pluginRoot)
}

$sourcePluginJson = Join-Path $pluginRoot 'plugin.json'
if (-not [System.IO.File]::Exists($sourcePluginJson)) {
    Stop-Install ('插件清单不存在: ' + $sourcePluginJson)
}

$sourceMcpConfig = Join-Path $pluginRoot 'mcp_config.json'
$sourceMcpDir = Join-Path $pluginRoot 'mcp'
$sourceMcpServer = Join-Path $sourceMcpDir 'server.mjs'
$sourceMcpApp = Join-Path $sourceMcpDir 'app.html'

foreach ($requiredSource in @($sourceMcpConfig, $sourceMcpServer, $sourceMcpApp)) {
    if (-not [System.IO.File]::Exists($requiredSource)) {
        Stop-Install ('MCP App 源文件不存在: ' + $requiredSource)
    }
}

$targetFull = Get-NormalizedPath -Path $TargetDir
$repoFull = Get-NormalizedPath -Path $repoRoot
$targetRoot = [System.IO.Path]::GetPathRoot($targetFull)

if ($targetFull.Length -le $targetRoot.Length) {
    Stop-Install ('拒绝安装到磁盘根目录: ' + $targetFull)
}

if ([string]::Equals($targetFull, $repoFull, [System.StringComparison]::OrdinalIgnoreCase)) {
    Stop-Install ('拒绝安装到仓库根目录: ' + $targetFull)
}

if ($repoFull.StartsWith($targetFull + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)) {
    Stop-Install ('拒绝安装到仓库根目录的上级: ' + $targetFull)
}

# ---------------------------------------------------------------- 清理与复制

Write-Output ('[INFO] 插件源: ' + $pluginRoot)
Write-Output ('[INFO] 安装目标: ' + $targetFull)

if ($Clean -and [System.IO.Directory]::Exists($targetFull)) {
    Write-Step '检测到 -Clean，先移除旧安装目录。'
    Remove-Item -LiteralPath $targetFull -Recurse -Force
}

[void][System.IO.Directory]::CreateDirectory($targetFull)

$pluginEntries = @(Get-ChildItem -LiteralPath $pluginRoot -Force)
foreach ($entry in $pluginEntries) {
    Copy-Item -LiteralPath $entry.FullName -Destination $targetFull -Recurse -Force
}

# 显式同步 MCP App 三件套，避免依赖通用复制对目录结构的隐含假设。
$mcpDest = Join-Path $targetFull 'mcp'
[void][System.IO.Directory]::CreateDirectory($mcpDest)
Copy-Item -LiteralPath $sourceMcpConfig -Destination (Join-Path $targetFull 'mcp_config.json') -Force
Copy-Item -LiteralPath $sourceMcpServer -Destination (Join-Path $mcpDest 'server.mjs') -Force
Copy-Item -LiteralPath $sourceMcpApp -Destination (Join-Path $mcpDest 'app.html') -Force

Write-Pass '已复制 mcp_config.json、mcp\server.mjs 与 mcp\app.html。'

$skillRoot = Join-Path $targetFull 'skills'
$skillRoot = Join-Path $skillRoot 'dsh-workbench'
$scriptsDest = Join-Path $skillRoot 'scripts'
$templatesDest = Join-Path $skillRoot 'templates'

[void][System.IO.Directory]::CreateDirectory($scriptsDest)
[void][System.IO.Directory]::CreateDirectory($templatesDest)

$sourceScripts = @(
    Get-ChildItem -LiteralPath (Join-Path $repoRoot 'scripts') -Filter '*.ps1' -File |
        Where-Object { $_.Name -ne 'install-plugin.ps1' }
)

if ($sourceScripts.Count -eq 0) {
    Stop-Install '仓库 scripts\ 下没有可同步的 .ps1 脚本。'
}

foreach ($sourceScript in $sourceScripts) {
    Copy-Item -LiteralPath $sourceScript.FullName -Destination $scriptsDest -Force
}

$sourceTemplates = @(Get-ChildItem -LiteralPath (Join-Path $repoRoot 'templates') -Filter '*.md' -File)
if ($sourceTemplates.Count -eq 0) {
    Stop-Install '仓库 templates\ 下没有可同步的 .md 模板。'
}

foreach ($sourceTemplate in $sourceTemplates) {
    Copy-Item -LiteralPath $sourceTemplate.FullName -Destination $templatesDest -Force
}

Write-Pass ('已复制插件结构、' + $sourceScripts.Count + ' 个脚本与 ' + $sourceTemplates.Count + ' 个模板。')

# ---------------------------------------------------------------- 安装后校验

$installedPluginJson = Join-Path $targetFull 'plugin.json'
if (-not [System.IO.File]::Exists($installedPluginJson)) {
    Stop-Install ('安装后缺少 plugin.json: ' + $installedPluginJson)
}

$jsonEncodingCheck = Test-FileIsUtf8NoBom -Path $installedPluginJson
if (-not $jsonEncodingCheck.Ok) {
    Stop-Install ('plugin.json 编码不合规: ' + $jsonEncodingCheck.Reason)
}

$pluginMeta = $null
try {
    $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
    $jsonText = [System.IO.File]::ReadAllText($installedPluginJson, $strictUtf8)
    $pluginMeta = $jsonText | ConvertFrom-Json
} catch {
    Stop-Install ('plugin.json 解析失败: ' + $_.Exception.Message)
}

$allowedFields = @('name', 'displayName', 'version', 'description', 'author', 'suggestedPrompts')
$actualFields = @($pluginMeta.PSObject.Properties | ForEach-Object { $_.Name })
$extraFields = @($actualFields | Where-Object { $allowedFields -notcontains $_ })
if ($extraFields.Count -gt 0) {
    Stop-Install ('plugin.json 含白名单外字段: ' + ($extraFields -join ', '))
}

foreach ($requiredField in $allowedFields) {
    if ($null -eq $pluginMeta.PSObject.Properties[$requiredField]) {
        Stop-Install ('plugin.json 缺少字段: ' + $requiredField)
    }
}

if ([string]$pluginMeta.name -ne 'dsh-workbench') {
    Stop-Install ('plugin.json name 必须为 dsh-workbench，实际为: ' + [string]$pluginMeta.name)
}

if (@($pluginMeta.suggestedPrompts).Count -ne 3) {
    Stop-Install ('plugin.json suggestedPrompts 必须为 3 条，实际为: ' + @($pluginMeta.suggestedPrompts).Count)
}

Write-Pass 'plugin.json 可解析，字段与 suggestedPrompts 数量合规。'

$installedMcpConfig = Join-Path $targetFull 'mcp_config.json'
$installedMcpServer = Join-Path $mcpDest 'server.mjs'
$installedMcpApp = Join-Path $mcpDest 'app.html'

foreach ($installedMcpFile in @($installedMcpConfig, $installedMcpServer, $installedMcpApp)) {
    if (-not [System.IO.File]::Exists($installedMcpFile)) {
        Stop-Install ('安装后缺少 MCP App 文件: ' + $installedMcpFile)
    }
}

$mcpConfigCheck = Test-FileIsUtf8NoBom -Path $installedMcpConfig
if (-not $mcpConfigCheck.Ok) {
    Stop-Install ('mcp_config.json 编码不合规: ' + $mcpConfigCheck.Reason)
}

$mcpConfigMeta = $null
try {
    $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
    $mcpConfigText = [System.IO.File]::ReadAllText($installedMcpConfig, $strictUtf8)
    $mcpConfigMeta = $mcpConfigText | ConvertFrom-Json
} catch {
    Stop-Install ('mcp_config.json 解析失败: ' + $_.Exception.Message)
}

if ($null -eq $mcpConfigMeta.mcpServers) {
    Stop-Install 'mcp_config.json 缺少 mcpServers 字段。'
}

$mcpServerEntry = $mcpConfigMeta.mcpServers.PSObject.Properties['dsh-workbench']
if ($null -eq $mcpServerEntry) {
    Stop-Install 'mcp_config.json 缺少 dsh-workbench 服务配置。'
}

if ([string]::IsNullOrWhiteSpace([string]$mcpServerEntry.Value.command)) {
    Stop-Install 'mcp_config.json 的 dsh-workbench 缺少 command 字段。'
}

foreach ($mcpAsset in @($installedMcpServer, $installedMcpApp)) {
    $mcpAssetCheck = Test-FileIsUtf8NoBom -Path $mcpAsset
    if (-not $mcpAssetCheck.Ok) {
        Stop-Install ('MCP App 资源编码不合规: ' + $mcpAsset + ' (' + $mcpAssetCheck.Reason + ')')
    }
}

Write-Pass 'mcp_config.json 可解析且含 dsh-workbench，mcp\server.mjs 与 mcp\app.html 均为 UTF-8 无 BOM。'

$nodeCommand = Get-Command node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($null -ne $nodeCommand) {
    $nodeCheckExitCode = 1
    $nodeCheckLog = Join-Path $env:TEMP ('dsh-node-check-' + [guid]::NewGuid().ToString('N') + '.log')
    try {
        $null = & $nodeCommand.Source --check $installedMcpServer 2> $nodeCheckLog
        $nodeCheckExitCode = $LASTEXITCODE
    } catch {
        $nodeCheckExitCode = 1
        [System.IO.File]::WriteAllText($nodeCheckLog, $_.Exception.Message)
    }

    $nodeCheckDetail = ''
    if ([System.IO.File]::Exists($nodeCheckLog)) {
        $nodeCheckDetail = ([System.IO.File]::ReadAllText($nodeCheckLog)).Trim()
        Remove-Item -LiteralPath $nodeCheckLog -Force -ErrorAction SilentlyContinue
    }

    if ($nodeCheckExitCode -ne 0) {
        Stop-Install ('node --check 校验 mcp\server.mjs 失败（exit ' + $nodeCheckExitCode + '）: ' + $nodeCheckDetail)
    }

    Write-Pass 'node --check 校验 mcp\server.mjs 通过。'
} else {
    Write-Step '未检测到 node 命令，跳过 mcp\server.mjs 语法校验。'
}

$mdFiles = @(Get-ChildItem -LiteralPath $targetFull -Recurse -Filter '*.md' -File)
if ($mdFiles.Count -eq 0) {
    Stop-Install '安装目录下未找到任何 .md 文件。'
}

foreach ($mdFile in $mdFiles) {
    $mdCheck = Test-FileIsUtf8NoBom -Path $mdFile.FullName
    if (-not $mdCheck.Ok) {
        Stop-Install ('.md 编码不合规: ' + $mdFile.FullName + ' (' + $mdCheck.Reason + ')')
    }
}

Write-Pass ('.md 编码合规（UTF-8 无 BOM，共 ' + $mdFiles.Count + ' 个）。')

$psFiles = @(Get-ChildItem -LiteralPath $targetFull -Recurse -Filter '*.ps1' -File)
if ($psFiles.Count -eq 0) {
    Stop-Install '安装目录下未找到任何 .ps1 文件。'
}

foreach ($psFile in $psFiles) {
    if (-not (Test-FileHasUtf8Bom -Path $psFile.FullName)) {
        Stop-Install ('.ps1 缺少 UTF-8 BOM: ' + $psFile.FullName)
    }

    if (-not (Test-Ps51Syntax -Path $psFile.FullName)) {
        Stop-Install ('.ps1 未通过 PowerShell 5.1 语法解析: ' + $psFile.FullName)
    }
}

Write-Pass ('.ps1 编码与 PS 5.1 语法合规（共 ' + $psFiles.Count + ' 个）。')

Write-Output ''
Write-Output ('[OK] 插件安装完成: ' + $targetFull)
Write-Output ('[OK] 技能脚本目录: ' + $scriptsDest)
Write-Output ('[OK] 模板目录: ' + $templatesDest)
exit 0
