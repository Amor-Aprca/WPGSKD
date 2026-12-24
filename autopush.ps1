<#
.SYNOPSIS
    Auto commit + push helper for this repository.

.DESCRIPTION
    Default (one-shot):
        powershell -NoProfile -ExecutionPolicy Bypass -File autopush.ps1
        -> git add -A, commit (if something changed), push origin main.

    Watch mode:
        powershell -NoProfile -ExecutionPolicy Bypass -File autopush.ps1 -Watch
        -> keeps polling the working tree; after the configured debounce period
           with no further changes, commits and pushes automatically.

.EXAMPLE
    .\autopush.ps1 -Message "feat: tweak downloader"
.EXAMPLE
    .\autopush.ps1 -Watch -DebounceSeconds 8
#>
[CmdletBinding()]
param(
    [string]$Repo = "M:\cwpf-dl\WPGSKD-main",
    [string]$Remote = "origin",
    [string]$Branch = "main",
    [string]$Message = "",
    [switch]$Watch,
    [int]$DebounceSeconds = 8,
    [int]$PollSeconds = 2,
    [int]$MaxRetries = 3
)

$ErrorActionPreference = "Continue"
$Repo = (Resolve-Path $Repo).Path

# Never block on an interactive credential dialog (watcher must fail fast instead).
$env:GIT_TERMINAL_PROMPT = "0"
$env:GCM_INTERACTIVE = "never"
$env:GH_PROMPT_DISABLED = "1"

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
    throw "git.exe not found. Install Git for Windows first (winget install Git.Git)."
}

$GitExe = Find-Git

if (-not (Test-Path (Join-Path $Repo ".git"))) {
    throw "Not a git repository: $Repo"
}

function Wait-IndexLock {
    $lock = Join-Path $Repo ".git\index.lock"
    for ($i = 0; $i -lt 60; $i++) {
        if (-not (Test-Path $lock)) { return }
        Start-Sleep -Milliseconds 500
    }
}

function Invoke-AutoPushOnce {
    param([string]$CommitMessage)

    Wait-IndexLock

    # Stage everything that is not ignored.
    & $GitExe -C $Repo add -A 2>&1 | Out-Null
    & $GitExe -C $Repo diff --cached --quiet 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) {
        return $false   # nothing staged -> nothing to do
    }

    if ([string]::IsNullOrWhiteSpace($CommitMessage)) {
        $CommitMessage = "auto: sync {0}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
    }

    & $GitExe -C $Repo commit -m $CommitMessage 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Host ("[{0}] commit failed (exit {1})" -f (Get-Date -Format "HH:mm:ss"), $LASTEXITCODE)
        return $false
    }

    for ($attempt = 1; $attempt -le $MaxRetries; $attempt++) {
        $pushOut = & $GitExe -C $Repo push $Remote $Branch 2>&1
        if ($LASTEXITCODE -eq 0) {
            Write-Host ("[{0}] pushed: {1}" -f (Get-Date -Format "HH:mm:ss"), $CommitMessage)
            return $true
        }
        $reason = (($pushOut | Select-Object -Last 3) -join " | ")
        Write-Host ("[{0}] push attempt {1} failed: {2}" -f (Get-Date -Format "HH:mm:ss"), $attempt, $reason)
        & $GitExe -C $Repo pull --rebase --autostash $Remote $Branch 2>&1 | Out-Null
        Start-Sleep -Seconds 2
    }
    Write-Host ("[{0}] push failed after {1} attempts" -f (Get-Date -Format "HH:mm:ss"), $MaxRetries)
    return $false
}

if (-not $Watch) {
    [void](Invoke-AutoPushOnce -CommitMessage $Message)
    exit 0
}

Write-Host ("[{0}] watching {1} (debounce {2}s, poll {3}s)" -f (Get-Date -Format "HH:mm:ss"), $Repo, $DebounceSeconds, $PollSeconds)
$firstDirty = $null

while ($true) {
    Start-Sleep -Seconds $PollSeconds
    $out = & $GitExe -C $Repo status --porcelain --untracked-files=all 2>$null
    if ($LASTEXITCODE -ne 0) { $firstDirty = $null; continue }

    $lines = @($out | Where-Object { $_ -and $_.Trim().Length -gt 0 })
    if ($lines.Count -gt 0) {
        if ($null -eq $firstDirty) { $firstDirty = Get-Date }
        if (((Get-Date) - $firstDirty).TotalSeconds -ge $DebounceSeconds) {
            [void](Invoke-AutoPushOnce -CommitMessage $Message)
            $firstDirty = $null
        }
    } else {
        $firstDirty = $null
    }
}
