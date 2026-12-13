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
    [string]$Model = "workbuddy/deepseek-v4.1-flash",

    [ValidateSet("off", "minimal", "low", "medium", "high", "xhigh", "max")]
    [string]$ReasoningEffort = "off",

    [ValidateRange(1, 2147483647)]
    [int]$TimeoutSec = 300,

    [string]$WatchScript = 'd:\Workspaces\03-桌面与效率工具\tools\dsh-flight-recorder\run-dsh-watch.ps1',

    [switch]$SkipValidate,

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

# 把参数序列格式化为可直接复制的命令行。
function Format-CommandLine {
    param([string[]]$CommandArgs)

    $segments = @($CommandArgs | ForEach-Object { Format-CommandArg -Value ([string]$_) })
    return ($segments -join " ")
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
$previewArgs = @("powershell.exe") + $watchArgs

# ---- 4. DryRun：只打印配置与命令预览，不调用看板脚本 ----
if ($DryRun) {
    Write-Output "[DRYRUN] 配置解析完成，未调用 run-dsh-watch.ps1。"
    Write-Output ("  PromptFile       : " + $promptPath)
    Write-Output ("  Title            : " + $Title)
    Write-Output ("  WorkDir          : " + $workPath)
    Write-Output ("  Mode             : " + $Mode)
    Write-Output ("  Project          : " + $projectName)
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

# ---- 5. 实际派发：先确认看板脚本存在，再调用并透传退出码 ----
if (-not [System.IO.File]::Exists($watchPath)) {
    Write-Output ("[FAIL] 看板监听脚本不存在: " + $watchPath)
    exit 2
}

Write-Output ("[INFO] 派发看板任务: " + $Title)
Write-Output ("[INFO] Project=" + $projectName + " Mode=" + $Mode + " Provider=" + $Provider + " Model=" + $Model + " ReasoningEffort=" + $ReasoningEffort + " TimeoutSec=" + $TimeoutSec)

& powershell.exe @watchArgs
$exitCode = $LASTEXITCODE
if ($null -eq $exitCode) {
    $exitCode = 0
}

Write-Output ("[INFO] run-dsh-watch.ps1 退出码: " + $exitCode)

# ---- 6. 非零退出码中文诊断：解释原因并给出可复制的升级重跑提示（退出码原样透传）----
if ($exitCode -ne 0) {
    $upgradeArgs = Get-RerunArgs -BaseArgs $previewArgs -Model "workbuddy/deepseek-v4-pro" -ReasoningEffort "low" -TimeoutSec "600"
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
