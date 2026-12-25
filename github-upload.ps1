<#
.SYNOPSIS
    手动把本仓库的改动提交并上传到 GitHub。双击 [上传更新].bat 调用，不自动运行。

.DESCRIPTION
    1. 对比本地工作区与上一次提交：没有改动就直接退出，不产生提交。
    2. 有改动 -> git add -A -> 提交；标题带日期时间，正文列出更新了哪些文件（A 新增 / M 修改 / D 删除 / R 重命名）。
    3. 对比本地 HEAD 与远端分支：不一致才推送；推送失败自动重试直到成功。
    4. 打印 GitHub 的提交链接和还原方法。

.PARAMETER Message
    可选：本次更新的说明，会写进提交正文第一行。
#>
[CmdletBinding()]
param(
    [string]$Repo = "",
    [string]$Remote = "origin",
    [string]$Branch = "main",
    [string]$Message = "",
    [int]$RetrySeconds = 5
)

$ErrorActionPreference = "Continue"
try { [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false) } catch { }

if ([string]::IsNullOrWhiteSpace($Repo)) {
    $Repo = $PSScriptRoot
    if ([string]::IsNullOrWhiteSpace($Repo)) { $Repo = Split-Path -Parent $MyInvocation.MyCommand.Path }
}

function Find-Git {
    $candidates = @(
        "C:\Program Files\Git\cmd\git.exe",
        "C:\Program Files (x86)\Git\cmd\git.exe",
        (Join-Path $env:LOCALAPPDATA "Programs\Git\cmd\git.exe"),
        (Join-Path $env:ProgramFiles "Git\bin\git.exe")
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path $c)) { return $c }
    }
    $cmd = Get-Command git -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw "找不到 git.exe，请先安装 Git for Windows"
}

$GitExe = Find-Git
$Repo = (Resolve-Path $Repo).Path
if (-not (Test-Path (Join-Path $Repo ".git"))) {
    Write-Host "这不是一个 git 仓库: $Repo"
    exit 2
}

function Invoke-Git {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]]$GitArgs)
    return & $GitExe -C $Repo @GitArgs
}

function Get-RemoteHead {
    $out = & $GitExe -C $Repo ls-remote $Remote "refs/heads/$Branch" 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $out) { return $null }
    return (($out | Select-Object -First 1) -split "\s+")[0].Trim()
}

Write-Host "仓库: $Repo"
Write-Host "远端: $Remote/$Branch"
Write-Host ""

# ---------- 第 1 步：本地有没有改动 ----------
$status = & $GitExe -C $Repo status --porcelain --untracked-files=all 2>$null
$dirty = @($status | Where-Object { $_ -and $_.Trim().Length -gt 0 })
$committed = $false

if ($dirty.Count -eq 0) {
    Write-Host "本地工作区没有改动。"
} else {
    Write-Host "检测到 $($dirty.Count) 项改动，准备提交..."
    & $GitExe -C $Repo add -A 2>&1 | Out-Null

    $staged = & $GitExe -C $Repo -c core.quotepath=false diff --cached --name-status 2>$null
    $stagedLines = @($staged | Where-Object { $_ -and $_.Trim().Length -gt 0 })

    if ($stagedLines.Count -eq 0) {
        Write-Host "改动文件全部在 .gitignore 里，无需提交。"
    } else {
        $stamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
        $subject = "更新 $stamp"

        $body = @()
        if (-not [string]::IsNullOrWhiteSpace($Message)) {
            $body += $Message
            $body += ""
        }
        $body += "更新时间: $stamp"
        $body += "更新文件 ($($stagedLines.Count)):"
        foreach ($line in $stagedLines) { $body += "  $line" }
        $bodyText = $body -join "`n"

        $commitOut = & $GitExe -C $Repo commit -m $subject -m $bodyText 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-Host "提交失败:"
            $commitOut | Select-Object -Last 5 | ForEach-Object { Write-Host "  $_" }
            exit 1
        }
        $committed = $true
        Write-Host "已提交: $subject"
        foreach ($line in $stagedLines) { Write-Host "  $line" }
    }
}

Write-Host ""

# ---------- 第 2 步：本地 HEAD 与远端对比 ----------
$localHead = (& $GitExe -C $Repo rev-parse HEAD 2>$null | Select-Object -First 1)
if (-not $localHead) { Write-Host "仓库还没有任何提交。"; exit 2 }
$localHead = $localHead.Trim()

$remoteHead = Get-RemoteHead
if (-not $remoteHead) {
    Write-Host "无法读取远端 $Remote/$Branch（网络/DNS/仓库不可达），本地提交已经保存在仓库里，稍后再运行本 bat 即可补传。"
    exit 1
}

if ($localHead -eq $remoteHead) {
    Write-Host "本地与 GitHub 一致（$localHead），无需上传。"
    exit 0
}

Write-Host "本地与 GitHub 不一致："
Write-Host "  本地 HEAD : $localHead"
Write-Host "  远端 HEAD : $remoteHead"
Write-Host ""

$pending = & $GitExe -C $Repo log --oneline "$remoteHead..$localHead" 2>$null
if ($pending) {
    Write-Host "待上传的提交:"
    $pending | ForEach-Object { Write-Host "  $_" }
    Write-Host ""
}

Write-Host "开始推送到 $Remote/$Branch ..."
$attempt = 0
while ($true) {
    $attempt++
    $pushOut = & $GitExe -C $Repo push $Remote $Branch 2>&1
    if ($LASTEXITCODE -eq 0) { break }

    $reason = (($pushOut | Select-Object -Last 2) -join " | ")
    Write-Host "第 $attempt 次推送失败: $reason"
    Write-Host "先同步远端再重试..."
    & $GitExe -C $Repo pull --rebase --autostash $Remote $Branch 2>&1 | Out-Null
    Start-Sleep -Seconds $RetrySeconds
}

# ---------- 第 3 步：确认远端已经等于本地 ----------
$check = Get-RemoteHead
if ($check -ne $localHead) {
    Write-Host "推送命令已返回，但远端 HEAD（$check）与本地（$localHead）不一致，请再运行一次本 bat。"
    exit 1
}

# ---------- 第 4 步：打印结果与还原方法 ----------
$webUrl = (& $GitExe -C $Repo remote get-url $Remote 2>$null | Select-Object -First 1)
$webUrl = $webUrl.Trim() -replace '\.git$', ''
if ($webUrl -match '^git@github\.com:(.+)$') { $webUrl = "https://github.com/" + $Matches[1] }

Write-Host ""
Write-Host "上传成功。"
Write-Host "  提交: $localHead"
Write-Host "  查看改动: $webUrl/commit/$localHead"
Write-Host ""
Write-Host "本次提交改了什么:"
& $GitExe -C $Repo -c core.quotepath=false show --name-status --format="  %h %s" $localHead 2>$null | Select-Object -First 40 | ForEach-Object { Write-Host $_ }
Write-Host ""
Write-Host "还原方法:"
Write-Host "  GitHub 网页: 打开上面的链接 -> 右上角 ... -> Revert -> 确认，即可生成一次反向提交。"
Write-Host "  本地命令  : git -C `"$Repo`" revert $localHead"
Write-Host "              然后再双击 [上传更新].bat 把反向提交传上去。"
exit 0
